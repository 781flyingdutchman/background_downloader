import Flutter
import UIKit
import BackgroundTasks
import os.log
import MobileCoreServices

let log = OSLog.init(subsystem: "BackgroundDownloader", category: "Downloader")

/// Main Downloader plugin object, handles incoming methodCalls
public class BDPlugin: NSObject, FlutterPlugin, UNUserNotificationCenterDelegate {
    
    static let instance = BDPlugin()
    
    public static var defaultResourceTimeout = 4 * 60 * 60.0 // in seconds
    public static var defaultRequestTimeout = 60.0 // in seconds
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
    public static var forceFailPostOnBackgroundChannel = false
    
    static var progressInfo = [String: (lastProgressUpdateTime: TimeInterval,
                                        lastProgressValue: Double,
                                        lastTotalBytesDone: Int64,
                                        lastNetworkSpeed: Double)]() // upadtetime, progress %, bytes, speed
    static var initialResponseDataProcessed = Set<String>() // by taskId
    static var uploaderForUrlSessionTaskIdentifier = [Int:Uploader]() // maps from UrlSessionTask TaskIdentifier
    static var haveregisteredNotificationCategories = false
    static var requireWiFi = RequireWiFi.asSetByTask // global setting
    static var taskIdsThatCanResume = Set<String>() // taskIds that can resume
    static var taskCanResumeById = [String: Bool]()
    static var canResumeWaiters = [String: [CheckedContinuation<Bool, Never>]]()
    static var taskIdsProgrammaticallyCanceledBeforeStart = Set<String>() // skips completion processing for these tasks
    static var taskIdsProgrammaticallyCanceledAfterStart = Set<String>() // skips error handling for these tasks
    static var suppressedUrlSessionTaskIdentifiers = Set<Int>() // skips completion & cleanup for superseded delayed URLSessionTasks
    static var tasksToReEnqueue = Set<Task>() // for when WiFi requirement changes
    static var notificationConfigJsonStrings = [String:String]() // by taskId
    static var remainingBytesToDownload = [String : Int64]()  // keyed by taskId
    static var responseBodyData = [String: [Data]]() // list of Data objects received for this UploadTask id
    static var tasksWithModifications = [String : Task]() // [taskId : Task with suggested filename]
    static var tasksWithContentLengthOverride = [String : Int64]() // [taskId : Content length]
    static var tasksWithTempUploadFile = [String : URL]() // [taskId : file URL]
    static var mimeTypes = [String : String]() // [taskId : mimeType]
    static var charSets = [String : String]() // [taskId : charSet]
    static var holdingQueue: HoldingQueue? = nil

    static func setTaskCanResume(taskId: String, canResume: Bool) {
        let waiters: [CheckedContinuation<Bool, Never>] = propertyLock.withLock {
            taskCanResumeById[taskId] = canResume
            return canResumeWaiters.removeValue(forKey: taskId) ?? []
        }
        for waiter in waiters {
            waiter.resume(returning: canResume)
        }
    }

    static func getTaskCanResume(taskId: String) -> Bool? {
        propertyLock.withLock {
            taskCanResumeById[taskId]
        }
    }

    static func clearTaskCanResume(taskId: String, completeWaitersWith value: Bool) {
        let waiters: [CheckedContinuation<Bool, Never>] = propertyLock.withLock {
            taskCanResumeById.removeValue(forKey: taskId)
            return canResumeWaiters.removeValue(forKey: taskId) ?? []
        }
        for waiter in waiters {
            waiter.resume(returning: value)
        }
    }

    private func isTaskKnownOrActive(taskId: String) async -> Bool {
        if let hq = BDPlugin.currentHoldingQueue() {
            if await hq.isEnqueued(taskId) {
                return true
            }
        }
        if NativeScheduled.has(taskId: taskId) {
            return true
        }
        if NativeDependent.has(taskId: taskId) {
            return true
        }
        if LogicalTaskManager.shared.hasTask(taskId: taskId) {
            return true
        }
        if ParallelDownloader.getDownload(for: taskId) != nil {
            return true
        }
        UrlSessionDelegate.createUrlSession()
        let suppressedIds = BDPlugin.propertyLock.withLock { BDPlugin.suppressedUrlSessionTaskIdentifiers }
        let urlSessionTasks = await UrlSessionDelegate.getAllUrlSessionTasks()
        return urlSessionTasks.contains {
            ($0.state == .running || $0.state == .suspended) &&
                !suppressedIds.contains($0.taskIdentifier) &&
                getTaskFrom(urlSessionTask: $0)?.taskId == taskId
        }
    }

    func awaitTaskCanResume(task: Task) async -> Bool {
        let taskId = task.taskId
        if NativeStore.shared.hasResumeData(taskId: taskId) {
            return true
        }
        if let cached = BDPlugin.getTaskCanResume(taskId: taskId) {
            return cached
        }
        if !task.allowPause {
            return false
        }
        UrlSessionDelegate.createUrlSession()
        let suppressedIds = BDPlugin.propertyLock.withLock { BDPlugin.suppressedUrlSessionTaskIdentifiers }
        if let downloadTask = await UrlSessionDelegate.getAllUrlSessionTasks().first(where: {
            ($0.state == .running || $0.state == .suspended) &&
                !suppressedIds.contains($0.taskIdentifier) &&
                getTaskFrom(urlSessionTask: $0)?.taskId == taskId
        }) as? URLSessionDownloadTask,
           let httpResponse = downloadTask.response as? HTTPURLResponse {
            let acceptRangesHeader = httpResponse.value(forHTTPHeaderField: "Accept-Ranges")
            let canResume = acceptRangesHeader?.lowercased() == "bytes" || httpResponse.statusCode == 206
            BDPlugin.setTaskCanResume(taskId: taskId, canResume: canResume)
            return canResume
        }
        let activeBeforeWait = await isTaskKnownOrActive(taskId: taskId)
        if !activeBeforeWait {
            if let cached = BDPlugin.getTaskCanResume(taskId: taskId) {
                return cached
            }
            return NativeStore.shared.hasResumeData(taskId: taskId)
        }
        return await withCheckedContinuation { continuation in
            let immediateValue: Bool? = BDPlugin.propertyLock.withLock {
                if let resolved = BDPlugin.taskCanResumeById[taskId] {
                    return resolved
                }
                BDPlugin.canResumeWaiters[taskId, default: []].append(continuation)
                return nil
            }
            if let immediateValue {
                continuation.resume(returning: immediateValue)
                return
            }
            if NativeStore.shared.hasResumeData(taskId: taskId) {
                BDPlugin.clearTaskCanResume(taskId: taskId, completeWaitersWith: true)
                return
            }
            _Concurrency.Task {
                if NativeStore.shared.hasResumeData(taskId: taskId) {
                    BDPlugin.clearTaskCanResume(taskId: taskId, completeWaitersWith: true)
                    return
                }
                if let resolved = BDPlugin.getTaskCanResume(taskId: taskId) {
                    BDPlugin.setTaskCanResume(taskId: taskId, canResume: resolved)
                    return
                }
                let stillActive = await self.isTaskKnownOrActive(taskId: taskId)
                if !stillActive && BDPlugin.getTaskCanResume(taskId: taskId) == nil {
                    let finalCanResume = NativeStore.shared.hasResumeData(taskId: taskId)
                    BDPlugin.clearTaskCanResume(taskId: taskId, completeWaitersWith: finalCanResume)
                }
            }
        }
    }

    func enqueueChunkTask(chunkTask: Task, resumeDataAsBase64String: String) async -> Bool {
        guard let chunkTaskJson = jsonStringFor(task: chunkTask) else {
            return false
        }
        if let hq = BDPlugin.currentHoldingQueue() {
            BDPlugin.clearTaskCanResume(taskId: chunkTask.taskId, completeWaitersWith: false)
            NativeStore.shared.deleteResumeData(taskId: chunkTask.taskId)
            await hq.add(
                item: EnqueueItem(
                    task: chunkTask,
                    notificationConfigJsonString: nil,
                    resumeDataAsBase64String: resumeDataAsBase64String
                ),
                beforeAdvance: {
                    processStatusUpdate(task: chunkTask, status: .enqueued)
                }
            )
            return true
        }
        return await doEnqueue(
            taskJsonString: chunkTaskJson,
            notificationConfigJsonString: nil,
            resumeDataAsBase64String: resumeDataAsBase64String
        )
    }

    func deleteChunkFilesIfParallel(task: Task, resumeData: ResumeData?) {
        guard isParallelDownloadTask(task: task),
              let data = resumeData?.data.data(using: .utf8),
              let chunks = try? JSONDecoder().decode([Chunk].self, from: data) else {
            return
        }
        let fileManager = FileManager.default
        for chunk in chunks {
            NativeStore.shared.deleteResumeData(taskId: chunk.task.taskId)
            if let chunkPath = getFilePath(for: chunk.task), fileManager.fileExists(atPath: chunkPath) {
                try? fileManager.removeItem(atPath: chunkPath)
            }
        }
    }

    static func currentHoldingQueue() -> HoldingQueue? {
        var needsConfigure = false
        let defaults = UserDefaults.standard
        let maxConcurrent = defaults.object(forKey: keyConfigHoldingQueueMaxConcurrent) as? Int ?? 1_000_000
        let maxConcurrentByHost = defaults.object(forKey: keyConfigHoldingQueueMaxConcurrentByHost) as? Int ?? 1_000_000
        let maxConcurrentByGroup = defaults.object(forKey: keyConfigHoldingQueueMaxConcurrentByGroup) as? Int ?? 1_000_000
        let hq = propertyLock.withLock { () -> HoldingQueue? in
            if let existing = holdingQueue {
                return existing
            }
            guard defaults.bool(forKey: keyConfigHoldingQueueActive) else {
                return nil
            }
            let created = HoldingQueue(
                maxConcurrent: maxConcurrent,
                maxConcurrentByHost: maxConcurrentByHost,
                maxConcurrentByGroup: maxConcurrentByGroup
            )
            holdingQueue = created
            needsConfigure = true
            return created
        }
        if let hq, needsConfigure {
            _Concurrency.Task {
                await hq.configure(
                    maxConcurrent: maxConcurrent,
                    maxConcurrentByHost: maxConcurrentByHost,
                    maxConcurrentByGroup: maxConcurrentByGroup
                )
            }
        }
        return hq
    }
    
    static var propertyLock: NSLock = NSLock() // used to synchronize access to static properties

    static func registerTempUploadFile(taskId: String, url: URL) {
        propertyLock.withLock {
            tasksWithTempUploadFile[taskId] = url
        }
        NativeStore.shared.put(namespace: .tempUploadFiles, key: taskId, payload: url.path)
    }

    static func removeTempUploadFile(taskId: String) {
        let inMemoryUrl = propertyLock.withLock {
            tasksWithTempUploadFile.removeValue(forKey: taskId)
        }
        let persistedPath = NativeStore.shared.delete(namespace: .tempUploadFiles, key: taskId)
        if let url = inMemoryUrl {
            try? FileManager.default.removeItem(at: url)
        }
        if let path = persistedPath, path != inMemoryUrl?.path {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
    
    public static var backgroundChannel: FlutterMethodChannel? // for native <-> plugin comms
    public static var callbackChannel: FlutterMethodChannel? // for native to trigger task callbacks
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
            if backgroundChannel == nil {
                backgroundChannel = FlutterMethodChannel(name: "com.bbflight.background_downloader.background", binaryMessenger: registrar.messenger())
                BDPlugin.callbackChannel = callbackChannel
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
        _ = currentHoldingQueue()
    }

    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        let messengerId = ObjectIdentifier(registrar.messenger())
        let shouldUnregister = BDPlugin.propertyLock.withLock {
            if BDPlugin.primaryMessengerId == messengerId {
                BDPlugin.backgroundChannel = nil
                BDPlugin.callbackChannel = nil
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
                await methodEnqueueAll(call: call, result: result)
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
                /// ParallelDownloadTask child updates
            case "chunkStatusUpdate":
                methodUpdateChunkStatus(call: call, result: result)
            case "chunkProgressUpdate":
                methodUpdateChunkProgress(call: call, result: result)
                /// internal use
            case "popResumeData":
                methodPopResumeData(result: result)
            case "popStatusUpdates":
                methodPopStatusUpdates(result: result)
            case "popProgressUpdates":
                methodPopProgressUpdates(result: result)
            case "registerCallbackDispatcher":
                methodRegisterCallbackDispatcher(call: call, result: result)
            case "registerLogicalTaskHandler":
                methodRegisterLogicalTaskHandler(call: call, result: result)
            case "unregisterLogicalTaskHandler":
                methodUnregisterLogicalTaskHandler(call: call, result: result)
            case "resumeLogicalTask":
                await methodResumeLogicalTask(call: call, result: result)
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
            case "forceFailPostOnBackgroundChannel":
                methodForceFailPostOnBackgroundChannel(call: call, result: result)
            case "testSuggestedFilename":
                methodTestSuggestedFilename(call: call, result: result)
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
        let ok = await enqueueValidatedTask(
            taskJsonString: taskJsonString,
            decodedTask: decodedTask,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: resumeDataAsBase64String,
            isResume: isResume
        )
        postResult(result: result, value: ok)
    }

    /// Resumes a paused or failed resumable task from native NativeStore
    private func methodResume(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let args = call.arguments as? [Any],
              let taskJsonString = args.first as? String,
              let task = taskFrom(jsonString: taskJsonString) else {
            postResult(result: result, value: false)
            return
        }
        let notificationConfigJsonString = args.count > 1 ? args[1] as? String : nil
        if isLogicalTask(task: task) || LogicalTaskManager.shared.hasTask(taskId: task.taskId) {
            NativeStore.shared.deletePausedTask(taskId: task.taskId)
            NativeStore.shared.deleteResumeData(taskId: task.taskId)
            let ok = await LogicalTaskManager.shared.resume(
                taskJsonString: taskJsonString,
                notificationConfigJsonString: notificationConfigJsonString
            )
            postResult(result: result, value: ok)
            return
        }
        guard let storedResume = NativeStore.shared.getResumeData(taskId: task.taskId) else {
            postResult(result: result, value: false)
            return
        }
        guard isDownloadTask(task: storedResume.task) || isDownloadTask(task: task) else {
            postResult(result: result, value: false)
            return
        }
        let ok = await enqueueValidatedTask(
            taskJsonString: taskJsonString,
            decodedTask: task,
            notificationConfigJsonString: notificationConfigJsonString,
            resumeDataAsBase64String: storedResume.data,
            isResume: true
        )
        postResult(result: result, value: ok)
    }

    private func enqueueValidatedTask(
        taskJsonString: String,
        decodedTask: Task,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        isResume: Bool
    ) async -> Bool {
        _ = await NativeRetry.cancelRetry(taskId: decodedTask.taskId, emitCanceled: false)
        _ = await NativeScheduled.cancelScheduled(taskId: decodedTask.taskId, emitCanceled: false)
        _ = NativeDependent.cancelDependent(taskId: decodedTask.taskId, emitCanceled: false)
        if !isResume {
            switch await NativeDependent.evaluateDependencies(task: decodedTask) {
            case .discard:
                return false
            case .wait(let remainingIds, let matchedAny):
                return await NativeDependent.enqueueDependent(
                    task: decodedTask,
                    rawTaskJsonString: taskJsonString,
                    notificationConfigJsonString: notificationConfigJsonString,
                    remainingIds: remainingIds,
                    initialMatchedAny: matchedAny
                )
            case .startImmediately:
                break
            }
        }
        if isLogicalTask(task: decodedTask) {
            if !isResume, let earliestDate = NativeScheduled.shouldSchedule(task: decodedTask) {
                return await NativeScheduled.schedule(
                    task: decodedTask,
                    rawTaskJsonString: taskJsonString,
                    notificationConfigJsonString: notificationConfigJsonString,
                    earliestStartDate: earliestDate
                )
            } else if isResume {
                NativeStore.shared.deletePausedTask(taskId: decodedTask.taskId)
                NativeStore.shared.deleteResumeData(taskId: decodedTask.taskId)
                return await LogicalTaskManager.shared.resume(
                    taskJsonString: taskJsonString,
                    notificationConfigJsonString: notificationConfigJsonString
                )
            } else {
                return await LogicalTaskManager.shared.enqueue(
                    taskJsonString: taskJsonString,
                    notificationConfigJsonString: notificationConfigJsonString
                )
            }
        }
        if !isResume, let earliestDate = NativeScheduled.shouldSchedule(task: decodedTask) {
            return await NativeScheduled.schedule(
                task: decodedTask,
                rawTaskJsonString: taskJsonString,
                notificationConfigJsonString: notificationConfigJsonString,
                earliestStartDate: earliestDate
            )
        }
        let hq = BDPlugin.currentHoldingQueue()
        if hq == nil {
            return await doEnqueue(
                taskJsonString: taskJsonString,
                notificationConfigJsonString: notificationConfigJsonString,
                resumeDataAsBase64String: resumeDataAsBase64String
            )
        } else {
            guard validateUrl(decodedTask) != nil else {
                os_log("Invalid url: %@", log: log, type: .info, decodedTask.url)
                return false
            }
            os_log("Enqueueing task with id %@ to the HoldingQueue", log: log, type: .info, decodedTask.taskId)
            BDPlugin.clearTaskCanResume(taskId: decodedTask.taskId, completeWaitersWith: false)
            NativeStore.shared.deletePausedTask(taskId: decodedTask.taskId)
            NativeStore.shared.deleteResumeData(taskId: decodedTask.taskId)
            await hq?.add(
                item: EnqueueItem(
                    task: decodedTask,
                    notificationConfigJsonString: notificationConfigJsonString,
                    resumeDataAsBase64String: resumeDataAsBase64String
                ),
                beforeAdvance: {
                    processStatusUpdate(task: decodedTask, status: .enqueued)
                }
            )
            return true
        }
    }

    private func methodTaskCanResume(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let taskJsonString = call.arguments as? String,
              let task = taskFrom(jsonString: taskJsonString) else {
            postResult(result: result, value: false)
            return
        }
        let canResume = await awaitTaskCanResume(task: task)
        postResult(result: result, value: canResume)
    }

    private func methodPausedTasks(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let group = call.arguments as? String
        let jsonStrings = NativeStore.shared.getAllPausedTasks(group: group).compactMap {
            jsonStringFor(task: $0)
        }
        result(jsonStrings)
    }

    private func methodGetResumeData(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let taskId = call.arguments as? String,
              let resumeData = NativeStore.shared.getResumeData(taskId: taskId),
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
        NativeStore.shared.putResumeData(resumeData)
        result(true)
    }

    private func methodRemoveResumeData(call: FlutterMethodCall, result: @escaping FlutterResult) {
        if let taskId = call.arguments as? String {
            NativeStore.shared.deleteResumeData(taskId: taskId)
        } else {
            NativeStore.shared.clearResumeData()
        }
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
                let ok = await self.enqueueValidatedTask(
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
    
    
    /// Do the actual enqueue as a URLSessionTask
    public func doEnqueue(taskJsonString: String, notificationConfigJsonString: String?, resumeDataAsBase64String: String, earliestBeginDate: Date? = nil, skipEnqueuedStatusUpdate: Bool = false) async -> Bool {
        let taskDescription = notificationConfigJsonString == nil ? taskJsonString : taskJsonString + separatorString + notificationConfigJsonString!
        var isResume = !resumeDataAsBase64String.isEmpty
        let resumeData = isResume ? Data(base64Encoded: resumeDataAsBase64String) : nil
        guard let task = taskFrom(jsonString: taskJsonString)
        else {
            os_log("Could not decode %@ to Task", log: log, taskJsonString)
            return false
        }
        if isLogicalTask(task: task) {
            return await LogicalTaskManager.shared.enqueue(taskJsonString: taskJsonString, notificationConfigJsonString: notificationConfigJsonString)
        }
        // Check if the file should be skipped (only for downloads, as an
        // upload's file always exists)
        if !isResume && isDownloadTask(task: task) {
            let skipThreshold = UserDefaults.standard.object(forKey: BDPlugin.keyConfigSkipExistingFiles) as? Int ?? -1
            // (not possible if the filename will be suggested by the server)
            if skipThreshold != -1 && task.filename != "?" {
                let filePath = getFilePath(for: task)
                if let path = filePath, FileManager.default.fileExists(atPath: path) {
                    do {
                        let attributes = try FileManager.default.attributesOfItem(atPath: path)
                        if let fileSize = attributes[.size] as? Int64 {
                            // threshold 0 skips any existing file, including an empty one
                            if skipThreshold == 0 || fileSize > skipThreshold * 1024 * 1024 {
                                processStatusUpdate(task: task, status: .complete, responseStatusCode: 304)
                                return true
                            }
                        }
                    } catch {
                        // Ignore
                    }
                }
            }
        }

        if notificationConfigJsonString != nil {
            BDPlugin.propertyLock.withLock {
                BDPlugin.notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
            }
        }
        isResume = isParallelDownloadTask(task: task) ? isResume : isResume && resumeData != nil
        let verb = isResume ? "Enqueueing (to resume)" : "Enqueueing"
        os_log("%@ task with id %@", log: log, type: .info, verb, task.taskId)
        UrlSessionDelegate.createUrlSession()
        guard let url = validateUrl(task) else
        {
            os_log("Invalid url: %@", log: log, type: .info, task.url)
            return false
        }
        BDPlugin.clearTaskCanResume(taskId: task.taskId, completeWaitersWith: false)
        let wasPaused = NativeStore.shared.deletePausedTask(taskId: task.taskId)
        NativeStore.shared.deleteResumeData(taskId: task.taskId)
        var baseRequest = URLRequest(url: url)
        baseRequest.httpMethod = task.httpRequestMethod
        for (key, value) in task.headers {
            // For UploadTask, copy headers
            // unless it's "Range" or "Content-Disposition" (case-insensitive).
            // For other task types, copy all headers.
            if !isUploadTask(task: task) ||
               (key.lowercased() != "range" && key.lowercased() != "content-disposition") {
                baseRequest.setValue(value, forHTTPHeaderField: key)
            }
        }
        let requiresWiFi = taskRequiresWiFi(task: task)
        if requiresWiFi {
            baseRequest.allowsCellularAccess = false
        }
        let success: Bool
        if isParallelDownloadTask(task: task) {
            // ParallelDownloadTask itself is not part of a urlSession, so handled separately
            baseRequest.httpMethod = "HEAD" // override
            success = await scheduleParallelDownload(task: task, taskDescription: taskDescription, baseRequest: baseRequest, resumeData: resumeDataAsBase64String)
        } else if isDownloadTask(task: task) || isDataTask(task: task)
        {
            success = await scheduleDownload(task: task, taskDescription: taskDescription, baseRequest: baseRequest, resumeData: resumeData, notificationConfigJsonString: notificationConfigJsonString, earliestBeginDate: earliestBeginDate, skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate)
        } else
        {
            success = await scheduleUpload(task: task, taskDescription: taskDescription, baseRequest: baseRequest, notificationConfigJsonString: notificationConfigJsonString, earliestBeginDate: earliestBeginDate, skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate)
        }
        if !success {
            if (isResume && !resumeDataAsBase64String.isEmpty) || wasPaused {
                NativeStore.shared.putResumeData(ResumeData(task: task, data: resumeDataAsBase64String))
            }
            if wasPaused {
                NativeStore.shared.putPausedTask(task)
            }
        }
        return success
    }
    
    
    /// Schedule a download task
    private func scheduleDownload(task: Task, taskDescription: String, baseRequest: URLRequest, resumeData: Data?, notificationConfigJsonString: String?, earliestBeginDate: Date? = nil, skipEnqueuedStatusUpdate: Bool = false) async -> Bool {
        var request = baseRequest
        if task.post != nil {
            // binary post holds one byte per character, so encode as Latin-1
            request.httpBody = (task.post ?? "").data(using: task.postIsBinary == true ? .isoLatin1 : .utf8)
        }
        let urlSessionDownloadTask = resumeData == nil ? UrlSessionDelegate.urlSession!.downloadTask(with: request) : UrlSessionDelegate.urlSession!.downloadTask(withResumeData: resumeData!)
        urlSessionDownloadTask.taskDescription = taskDescription
        urlSessionDownloadTask.priority = 1 - Float(task.priority) / 10
        if let earliestBeginDate {
            urlSessionDownloadTask.earliestBeginDate = earliestBeginDate
        } else if task.options?.hasBeforeStartCallback() == true ||
            task.options?.hasOnStartCallback() == true ||
            task.options?.auth != nil {
            urlSessionDownloadTask.earliestBeginDate = Date()
        }
        urlSessionDownloadTask.resume()
        await postEnqueuedStatusIfNotAlreadyDone(task: task, notificationConfigJsonString: notificationConfigJsonString, skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate)
        return true
    }
    
    /// Schedule an upload task
    ///
    /// For binary uploads, the mime-type will be set to [Task.mimeType] and the Content-Disposition header will be:
    /// - set to 'attachment = "filename"' if the task.headers field does not contain
    ///   an entry for 'Content-Disposition'
    /// - not set at all (i.e. omitted) if the task.headers field contains an entry
    ///   for 'Content-Disposition' with the value '' (an empty string)
    /// - set to the value of task.headers['Content-Disposition'] in all other cases
    private func scheduleUpload(task: Task, taskDescription: String, baseRequest: URLRequest, notificationConfigJsonString: String?, earliestBeginDate: Date? = nil, skipEnqueuedStatusUpdate: Bool = false) async -> Bool  {
        var request = baseRequest
        if isBinaryUploadTask(task: task) {
            // binary post can use uploadTask fromFile method
            os_log("Binary file upload", log: log, type: .debug)
            let fileUrl: URL
            // filename field can contain filename or a file url
            let unpackedFilename = unpack(packedString: task.filename)
            var maybeFileUrl = unpackedFilename.uri
            var filename = unpackedFilename.filename
            if (maybeFileUrl == nil) {
                // filePath mode
                guard let directory = try? directoryForTask(task: task) else {
                    os_log("Could not find directory for taskId %@", log: log, type: .info, task.taskId)
                    return false
                }
                fileUrl = directory.appendingPath(task.filename) // and filename is already unpacked
            } else {
                // URI mode
                maybeFileUrl = decodeToFileUrl(uri: maybeFileUrl!)
                if maybeFileUrl == nil {
                    os_log("Could not convert uri to file url for taskId %@", log: log, type: .info, task.taskId)
                    return false
                }
                if maybeFileUrl!.scheme != "file" {
                    os_log("File uri must be file scheme %@", log: log, type: .info, task.taskId)
                    return false
                }
                if filename == nil {
                    // attemp to set a filename for the uploaded file in the task object
                    let derivedFilename = URL(fileURLWithPath: maybeFileUrl!.path).lastPathComponent
                    let newTask = task.copyWith(filename: pack(filename: derivedFilename, uri: maybeFileUrl!))
                    storeModifiedTask(task: newTask)
                    filename = derivedFilename
                }
                fileUrl = maybeFileUrl!
            }
            let startedBinaryUploadAccess = fileUrl.startAccessingSecurityScopedResource()
            defer {
                if startedBinaryUploadAccess {
                    fileUrl.stopAccessingSecurityScopedResource()
                }
            }
            if !FileManager.default.fileExists(atPath: fileUrl.path) {
                os_log("Could not find file %@ for taskId %@", log: log, type: .info, fileUrl.path, task.taskId)
                return false
            }
            let rawMimeType = task.mimeType?.isEmpty == true
                ? getMimeType(fromFilename: fileUrl.path)
                : task.mimeType ?? "application/octet-stream"
            let sanitizedMimeType = sanitizeHeaderValue(rawMimeType)
            let resolvedMimeType = sanitizedMimeType.isEmpty ? "application/octet-stream" : sanitizedMimeType
            request.setValue(resolvedMimeType, forHTTPHeaderField: "Content-Type")
            let taskContentDisposition = task.headers["Content-Disposition"] ?? task.headers["content-disposition"]
            if (taskContentDisposition != "") {
                if taskContentDisposition == nil {
                    if let encodedFilename = filename?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                        request.setValue("attachment; filename=\"\(encodedFilename)\"", forHTTPHeaderField: "Content-Disposition")
                    } else {
                        os_log("Could not encode task.fileName %@", log: log, type: .info, task.filename)
                        return false
                    }
                } else {
                    request.setValue(sanitizeHeaderValue(taskContentDisposition!), forHTTPHeaderField: "Content-Disposition")
                }
            }
            var uploadFileUrl = fileUrl // if no range given
            if let rangeHeader = task.headers["Range"] {
                // determine the start and content length from the range header
                let regex = try? NSRegularExpression(pattern: #"bytes=(\d+)-(\d*)"#)
                let range = NSRange(rangeHeader.startIndex..<rangeHeader.endIndex, in: rangeHeader)
                if let match = regex?.firstMatch(in: rangeHeader, options: [], range: range) {
                    if let startRange = Range(match.range(at: 1), in: rangeHeader),
                       let start = UInt64(rangeHeader[startRange]) {
                        let fileSize: UInt64
                        do {
                            let attributes = try FileManager.default.attributesOfItem(atPath: fileUrl.path)
                            guard let size = attributes[.size] as? UInt64 else {
                                os_log("Could not get file size", log: log, type: .info)
                                return false
                            }
                            fileSize = size
                        } catch {
                            os_log("Could not get file size", log: log, type: .info)
                            return false
                        }
                        let contentLength: UInt64
                        if let endRange = Range(match.range(at: 2), in: rangeHeader),
                           let end = UInt64(rangeHeader[endRange]) {
                            guard start <= end && end < fileSize else {
                                os_log("Invalid Range header bounds %@ for file size %llu", log: log, type: .info, rangeHeader, fileSize)
                                return false
                            }
                            contentLength = end - start + 1
                        } else {
                            guard start < fileSize else {
                                os_log("Invalid Range start %@ for file size %llu", log: log, type: .info, rangeHeader, fileSize)
                                return false
                            }
                            contentLength = fileSize - start
                        }
                        // create the partial file for upload
                        if let tempFileUrl = createTempFileWithRange(from: fileUrl, start: start, contentLength: contentLength) {
                            BDPlugin.registerTempUploadFile(taskId: task.taskId, url: tempFileUrl)
                            uploadFileUrl = tempFileUrl
                        }
                        else {
                            os_log("Could not create temp file for partial upload", log: log, type: .info)
                            return false
                        }
                    } else {
                        os_log("Invalid Range header %@", log: log, type: .info, rangeHeader)
                        return false
                    }
                } else {
                    os_log("Invalid Range header %@", log: log, type: .info, rangeHeader)
                    return false
                }
            }
            let urlSessionUploadTask = UrlSessionDelegate.urlSession!.uploadTask(with: request, fromFile: uploadFileUrl)
            urlSessionUploadTask.taskDescription = taskDescription
            urlSessionUploadTask.priority = 1 - Float(task.priority) / 10
            if let earliestBeginDate {
                urlSessionUploadTask.earliestBeginDate = earliestBeginDate
            } else if task.options?.hasBeforeStartCallback() == true ||
                task.options?.hasOnStartCallback() == true ||
                task.options?.auth != nil {
                urlSessionUploadTask.earliestBeginDate = Date()
            }
            urlSessionUploadTask.resume()
        }
        else {
            // multi-part upload
            os_log("Multipart file upload", log: log, type: .debug)
            let uploader = Uploader(task: task)
            if !uploader.createMultipartFile() {
                return false
            }
            request.setValue("multipart/form-data; boundary=\(uploader.boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue("UTF-8", forHTTPHeaderField: "Accept-Charset")
            request.setValue("Keep-Alive", forHTTPHeaderField: "Connection")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let urlSessionUploadTask = UrlSessionDelegate.urlSession!.uploadTask(with: request, fromFile: uploader.outputFileUrl())
            urlSessionUploadTask.taskDescription = taskDescription
            urlSessionUploadTask.priority = 1 - Float(task.priority) / 10
            if let earliestBeginDate {
                urlSessionUploadTask.earliestBeginDate = earliestBeginDate
            } else if task.options?.hasBeforeStartCallback() == true ||
                task.options?.hasOnStartCallback() == true ||
                task.options?.auth != nil {
                urlSessionUploadTask.earliestBeginDate = Date()
            }
            BDPlugin.propertyLock.withLock {
                BDPlugin.uploaderForUrlSessionTaskIdentifier[urlSessionUploadTask.taskIdentifier] = uploader
            }
            BDPlugin.registerTempUploadFile(taskId: task.taskId, url: uploader.outputFileUrl())
            urlSessionUploadTask.resume()
        }
        await postEnqueuedStatusIfNotAlreadyDone(task: task, notificationConfigJsonString: notificationConfigJsonString, skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate)
        return true
    }
    
    /// Post [TaskStatus.enqueued] only if this was not already done when adding the task to the [holdingQueue]
    func postEnqueuedStatusIfNotAlreadyDone(task: Task, notificationConfigJsonString: String?, skipEnqueuedStatusUpdate: Bool = false) async {
        if skipEnqueuedStatusUpdate {
            return
        }
        let isHeld = await BDPlugin.currentHoldingQueue()?.isEnqueued(task.taskId) ?? false
        if !isHeld {
            processStatusUpdate(task: task, status: TaskStatus.enqueued)
        }
        // register the enqueue with the notification service (for accurate groupnotification count)
        await registerEnqueue(task: task, notificationConfigJsonString: notificationConfigJsonString, success: true)
    }
    
    /// Resets the downloadworker by cancelling all ongoing download tasks
    ///
    /// Returns the number of tasks canceled
    private func methodReset(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let group = call.arguments as! String
        var counter = NativeDependent.resetGroup(group)
        counter += await LogicalTaskManager.shared.reset(group: group)
        counter += await NativeRetry.resetGroup(group)
        counter += await NativeScheduled.resetGroup(group)
        let hq = BDPlugin.currentHoldingQueue()
        counter += await hq?.cancelAllTasks(group: group) ?? 0
        let pausedTasksInGroup = NativeStore.shared.getAllPausedTasks(group: group)
        for pausedTask in pausedTasksInGroup {
            let storedResume = NativeStore.shared.getResumeData(taskId: pausedTask.taskId)
            deleteChunkFilesIfParallel(task: pausedTask, resumeData: storedResume)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [pausedTask.taskId])
            processStatusUpdate(task: pausedTask, status: .canceled)
            counter += 1
        }
        let deletedResumeData = NativeStore.shared.deleteResumeDataForGroup(group)
        for rd in deletedResumeData {
            deleteChunkFilesIfParallel(task: rd.task, resumeData: rd)
        }
        NativeStore.shared.deletePausedTasksForGroup(group)
        let tasksToCancel = await UrlSessionDelegate.getAllUrlSessionTasks(group: group)
        for urlSessionTask in tasksToCancel {
            if NativeScheduled.logicalSentinelTaskId(from: urlSessionTask.taskDescription) != nil {
                continue
            }
            let isSuppressed = BDPlugin.propertyLock.withLock {
                BDPlugin.suppressedUrlSessionTaskIdentifiers.contains(urlSessionTask.taskIdentifier)
            }
            if isSuppressed {
                continue
            }
            if let task = getTaskFrom(urlSessionTask: urlSessionTask) {
                BDPlugin.removeTempUploadFile(taskId: task.taskId)
                if logicalParentId(task: task) == nil {
                    counter += 1
                }
            } else {
                counter += 1
            }
            urlSessionTask.cancel()
        }
        let parallelDownloads = ParallelDownloader.allDownloads(group: group)
        for download in parallelDownloads {
            download.cancelTask()
            if logicalParentId(task: download.parentTask) == nil {
                counter += 1
            }
        }
        os_log("reset removed %d unfinished tasks", log: log, type: .debug, counter)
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
        var seenTaskIds = Set<String>()
        var tasksAsListOfJsonStrings = [String]()
        for logicalJson in LogicalTaskManager.shared.allTasksJsonStrings(group: group) {
            if let task = taskFrom(jsonString: logicalJson),
               seenTaskIds.insert(task.taskId).inserted {
                tasksAsListOfJsonStrings.append(logicalJson)
            }
        }
        for scheduledJson in NativeScheduled.allTaskJsonStrings(group: group) {
            if let task = taskFrom(jsonString: scheduledJson),
               logicalParentId(task: task) == nil,
               seenTaskIds.insert(task.taskId).inserted {
                tasksAsListOfJsonStrings.append(scheduledJson)
            }
        }
        for dependentJson in NativeDependent.allTaskJsonStrings(group: group) {
            if let task = taskFrom(jsonString: dependentJson),
               logicalParentId(task: task) == nil,
               seenTaskIds.insert(task.taskId).inserted {
                tasksAsListOfJsonStrings.append(dependentJson)
            }
        }
        let retryTaskIds = NativeRetry.allTaskIds()
        if includeWaitingToRetry {
            for retryTask in NativeRetry.allTasks(group: group) where logicalParentId(task: retryTask) == nil {
                if seenTaskIds.insert(retryTask.taskId).inserted, let json = jsonStringFor(task: retryTask) {
                    tasksAsListOfJsonStrings.append(json)
                }
            }
        }
        let hq = BDPlugin.currentHoldingQueue()
        if let heldTasks = await hq?.allTasks(group: group) {
            for task in heldTasks where logicalParentId(task: task) == nil {
                if seenTaskIds.insert(task.taskId).inserted, let json = jsonStringFor(task: task) {
                    tasksAsListOfJsonStrings.append(json)
                }
            }
        }
        UrlSessionDelegate.createUrlSession()
        if let urlSessionTasks = await UrlSessionDelegate.urlSession?.allTasks {
            let suppressedIds = BDPlugin.propertyLock.withLock { BDPlugin.suppressedUrlSessionTaskIdentifiers }
            for urlSessionTask in urlSessionTasks where (urlSessionTask.state == .running || urlSessionTask.state == .suspended) && !suppressedIds.contains(urlSessionTask.taskIdentifier) {
                if let task = getTaskFrom(urlSessionTask: urlSessionTask),
                   logicalParentId(task: task) == nil,
                   (includeWaitingToRetry || !retryTaskIds.contains(task.taskId)),
                   group == nil || task.group == group,
                   seenTaskIds.insert(task.taskId).inserted,
                   let json = jsonStringFor(task: task) {
                    tasksAsListOfJsonStrings.append(json)
                }
            }
        }
        for task in ParallelDownloader.allTasks(group: group) where logicalParentId(task: task) == nil {
            if seenTaskIds.insert(task.taskId).inserted, let json = jsonStringFor(task: task) {
                tasksAsListOfJsonStrings.append(json)
            }
        }
        os_log("Returning %d unfinished tasks", log: log, type: .debug, tasksAsListOfJsonStrings.count)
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
        os_log("Canceling taskIds %@", log: log, type: .info, taskIds)
        var nonLogicalIds = [String]()
        for id in taskIds {
            if NativeDependent.cancelDependent(taskId: id, emitCanceled: true) {
                continue
            }
            if await NativeScheduled.cancelScheduled(taskId: id, emitCanceled: true) {
                continue
            }
            if await LogicalTaskManager.shared.cancel(taskId: id) {
                continue
            }
            nonLogicalIds.append(id)
        }
        if !nonLogicalIds.isEmpty {
            var remainingIds = [String]()
            for id in nonLogicalIds {
                if !(await NativeRetry.cancelRetry(taskId: id, emitCanceled: true)) {
                    remainingIds.append(id)
                }
            }
            if !remainingIds.isEmpty {
                let hq = BDPlugin.currentHoldingQueue()
                let taskIdsRemovedFromHoldingQueue = await hq?.cancelTasksWithIds(remainingIds) ?? []
                let taskIdsRemaining = remainingIds.filter({ !taskIdsRemovedFromHoldingQueue.contains($0) })
                let tasksToCancel = await UrlSessionDelegate.getAllUrlSessionTasks().filter({
                    guard let task = getTaskFrom(urlSessionTask: $0) else { return false }
                    return taskIdsRemaining.contains(task.taskId)
                })
                var activeCanceledIds = Set<String>()
                for urlSessionTask in tasksToCancel {
                    if let task = getTaskFrom(urlSessionTask: urlSessionTask) {
                        activeCanceledIds.insert(task.taskId)
                    }
                    urlSessionTask.cancel()
                }
                // cancel all ParallelDownloadTasks (they would not have shown up in tasksToCancel)
                for id in taskIdsRemaining {
                    if let pd = ParallelDownloader.getDownload(for: id) {
                        activeCanceledIds.insert(id)
                        pd.cancelTask()
                    }
                }
                for id in taskIdsRemaining where !activeCanceledIds.contains(id) {
                    if let pausedTask = NativeStore.shared.getPausedTask(taskId: id) {
                        let storedResume = NativeStore.shared.getResumeData(taskId: id)
                        deleteChunkFilesIfParallel(task: pausedTask, resumeData: storedResume)
                        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [pausedTask.taskId])
                        processStatusUpdate(task: pausedTask, status: .canceled)
                    }
                }
            }
        }
        return true
    }
    
    
    
    /// Returns Task for this taskId, or nil
    private func methodTaskForId(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let taskId = call.arguments as! String
        if let logicalJson = LogicalTaskManager.shared.taskJsonString(forId: taskId) {
            result(logicalJson)
            return
        }
        if let scheduledJson = NativeScheduled.taskJsonString(forId: taskId),
           let scheduledTask = taskFrom(jsonString: scheduledJson),
           logicalParentId(task: scheduledTask) == nil {
            result(scheduledJson)
            return
        }
        if let dependentJson = NativeDependent.taskJsonString(forId: taskId),
           let dependentTask = taskFrom(jsonString: dependentJson),
           logicalParentId(task: dependentTask) == nil {
            result(dependentJson)
            return
        }
        if let retryTask = NativeRetry.taskForId(taskId),
           logicalParentId(task: retryTask) == nil,
           let json = jsonStringFor(task: retryTask) {
            result(json)
            return
        }
        let hq = BDPlugin.currentHoldingQueue()
        var foundTask = await hq?.taskForId(taskId)
        if foundTask == nil {
            foundTask = await UrlSessionDelegate.getTaskWithId(taskId: taskId)
        }
        if foundTask == nil {
            foundTask = ParallelDownloader.getDownload(for: taskId)?.parentTask
        }
        if foundTask == nil {
            foundTask = NativeStore.shared.getPausedTask(taskId: taskId)
        }
        if let task = foundTask, logicalParentId(task: task) != nil {
            result(nil)
            return
        }
        result(foundTask == nil ? nil : jsonStringFor(task: foundTask!))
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
    ///
    /// - Parameter taskId: The ID of the task to pause.
    /// - Returns: `true` if the pause was likely successful, `false` otherwise.
    func pauseSingleTask(taskId: String) async -> Bool {
        if NativeDependent.has(taskId: taskId) {
            return NativeDependent.pauseDependent(taskId: taskId)
        }
        if NativeScheduled.has(taskId: taskId) {
            return await NativeScheduled.pauseScheduled(taskId: taskId)
        }
        if LogicalTaskManager.shared.hasTask(taskId: taskId) {
            return await LogicalTaskManager.shared.pause(taskId: taskId)
        }
        if NativeRetry.has(taskId: taskId) {
            return false
        }
        if await BDPlugin.currentHoldingQueue()?.pauseTask(taskId: taskId) == true {
            return true
        }
        UrlSessionDelegate.createUrlSession()
        BDPlugin.propertyLock.withLock({
            _ = BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.insert(taskId)
        })
        
        guard let urlSessionTask = await UrlSessionDelegate.getUrlSessionTaskWithId(taskId: taskId) as? URLSessionDownloadTask,
              let task = await UrlSessionDelegate.getTaskWithId(taskId: taskId)
        else {
            // no regular task found, return if there's no ParalleldownloadTask either
            BDPlugin.propertyLock.withLock({
                _ = BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.remove(taskId)
            })
            if let parallelDownloadTask = ParallelDownloader.getDownload(for: taskId) {
                if await parallelDownloadTask.pauseTask() {
                    os_log("Paused task with taskId %@", log: log, type: .info, taskId)
                    return true
                } else {
                    os_log("Could not pause taskId %@", log: log, type: .info, taskId)
                    return false
                }
            } else {
                os_log("Could not pause task %@, or task not found", log: log, type: .info, taskId)
                return false
            }
        }
        
        guard let resumeData = await urlSessionTask.cancelByProducingResumeData() else {
            os_log("Could not pause task %@ (cannot produce resume data)", log: log, type: .info, taskId)
            if logicalParentId(task: task) == nil {
                processStatusUpdate(task: task, status: .failed, taskException: TaskException(type: .resume, description: "Task was paused but cannot resume"))
            }
            return false
        }
        
        if processResumeData(task: task, resumeData: resumeData) {
            processStatusUpdate(task: task, status: .paused)
            os_log("Paused task with taskId %@", log: log, type: .info, taskId)
            // update 'paused' notification if needed
            let notificationConfigJsonString = BDPlugin.propertyLock.withLock {
                BDPlugin.notificationConfigJsonStrings[taskId]
            }
            if let notificationConfigJsonString = notificationConfigJsonString,
               let notificationConfig = notificationConfigFrom(jsonString: notificationConfigJsonString)
            {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    updateNotification(task: task, notificationType: .paused, notificationConfig: notificationConfig)
                }
            }
            BDPlugin.propertyLock.withLock({
                _ = BDPlugin.progressInfo.removeValue(forKey: taskId) // ensure .running update on resume
                BDPlugin.initialResponseDataProcessed.remove(taskId)
            })
            return true
        } else {
            os_log("Could not post resume data for taskId %@: task paused but cannot be resumed", log: log, type: .info, taskId)
            processStatusUpdate(task: task, status: .failed, taskException: TaskException(type: .resume, description: "Task was paused but cannot resume"))
            return false
        }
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
        if (taskStatusOrdinal == nil) {
            NativeStore.shared.deletePausedTask(taskId: task.taskId)
            NativeStore.shared.deleteResumeData(taskId: task.taskId)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [task.taskId])
        } else {
            let status = TaskStatus(rawValue: taskStatusOrdinal!)!
            if isFinalState(status: status) {
                NativeStore.shared.deletePausedTask(taskId: task.taskId)
                NativeStore.shared.deleteResumeData(taskId: task.taskId)
            }
            let notificationType = notificationTypeForTaskStatus(status: status)
            updateNotification(task: task, notificationType: notificationType, notificationConfig: notificationConfig)
        }
        result(nil)
    }
    
    
    /// Resume data is managed natively on iOS; returns an empty JSON object.
    private func methodPopResumeData(result: @escaping FlutterResult) {
        result("{}")
    }
    
    /// Returns a JSON String of a map of status updates, keyed by taskId, that has been stored
    /// locally because they could not be delivered to the Dart side.
    /// Local storage of this map is then cleared
    private func methodPopStatusUpdates(result: @escaping FlutterResult) {
        popLocalStorage(namespace: .statusUpdates, result: result)
    }
    
    /// Returns a JSON String of a map of progress updates, keyed by taskId, that has been stored
    /// locally because they could not be delivered to the Dart side.
    /// Local storage of this map is then cleared
    private func methodPopProgressUpdates(result: @escaping FlutterResult) {
        popLocalStorage(namespace: .progressUpdates, result: result)
    }
    
    /// Pops and returns locally stored map for [namespace] as a JSON String, via the FlutterResult
    private func popLocalStorage(namespace: NativeStoreNamespace, result: @escaping FlutterResult) {
        let map = NativeStore.shared.popAll(namespace: namespace)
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
        let args = call.arguments as! [Any]
        let taskJsonMapString = args[0] as? String
        var filePath = args[1] as? String
        var securityScopedUrl: URL? = nil
        if filePath == nil {
            guard let task = taskFrom(jsonString: taskJsonMapString!)
            else {
                return
            }
            if isUriTask(task: task) {
                let unpacked = unpack(packedString: task.filename)
                if let uri = unpacked.uri {
                    let resolvedFileUrl = decodeToFileUrl(uri: uri)
                    if let directoryUri = uriFromStringValue(maybePacked: task.directory),
                       let resolvedDirUrl = decodeToFileUrl(uri: directoryUri),
                       let resolvedFileUrl = resolvedFileUrl,
                       !isFileURL(resolvedFileUrl, within: resolvedDirUrl) {
                        os_log("Refusing to open file outside task directoryUri: %@", log: log, type: .error, resolvedFileUrl.path)
                        return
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
    private func methodUpdateChunkStatus(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as! [Any]
        guard
            let taskId = args[0] as? String,
            let chunkTaskId = args[1] as? String,
            let statusRawvalue = args[2] as? Int,
            let status = TaskStatus(rawValue: statusRawvalue),
            let parallelDownloadTask = ParallelDownloader.getDownload(for: taskId)
        else {
            os_log("Could not process chunkStatusUpdate", log: log, type: .info)
            result(nil)
            return
        }
        let exceptionJson = args[3] as? String
        let exception = exceptionJson != nil ? taskException(jsonString: exceptionJson!) : nil
        let responseBody = args[4] as? String
        parallelDownloadTask.chunkStatusUpdate(chunkTaskId: chunkTaskId, status: status, taskException: exception, responseBody: responseBody)
        result(nil)
    }
    
    private func methodUpdateChunkProgress(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as! [Any]
        guard
            let taskId = args[0] as? String,
            let chunkTaskId = args[1] as? String,
            let progress = args[2] as? Double,
            let parallelDownloadTask = ParallelDownloader.getDownload(for: taskId)
        else {
            result(nil)
            return
        }
        parallelDownloadTask.chunkProgressUpdate(chunkTaskId: chunkTaskId, progress: progress)
        result(nil)
    }
    
    /// Return the authorization status of a permission, passed as the rawValue of the
    /// [Permissionequest] enum
    private func methodPermissionStatus(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let permissionType = PermissionType(rawValue: call.arguments as! Int)!
        let status = await getPermissionStatus(for: permissionType)
        result(status.rawValue)
    }
    
    /// Request this permission, passed as the rawValue of the [Permissionequest] enum
    private func methodRequestPermission(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        let permissionType = PermissionType(rawValue: call.arguments as! Int)!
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
        let defaults = UserDefaults.standard
        if args.isEmpty { // deactivate the holding queue and flush held items
            _ = BDPlugin.currentHoldingQueue()
            defaults.set(false, forKey: BDPlugin.keyConfigHoldingQueueActive)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost)
            defaults.removeObject(forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup)
            let oldQueue = BDPlugin.propertyLock.withLock {
                let q = BDPlugin.holdingQueue
                BDPlugin.holdingQueue = nil
                return q
            }
            await oldQueue?.shutdownAndDrain()
        } else {
            let maxConcurrent = args[0] as! Int
            let maxConcurrentByHost = args[1] as! Int
            let maxConcurrentByGroup = args[2] as! Int
            defaults.set(true, forKey: BDPlugin.keyConfigHoldingQueueActive)
            defaults.set(maxConcurrent, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrent)
            defaults.set(maxConcurrentByHost, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByHost)
            defaults.set(maxConcurrentByGroup, forKey: BDPlugin.keyConfigHoldingQueueMaxConcurrentByGroup)
            let hq = BDPlugin.propertyLock.withLock {
                let q = BDPlugin.holdingQueue ?? HoldingQueue()
                BDPlugin.holdingQueue = q
                return q
            }
            await hq.configure(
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
        BDPlugin.forceFailPostOnBackgroundChannel = call.arguments as! Bool
        result(nil)
    }
    
    /// Tests the content-disposition and url translation
    ///
    /// For testing only
    private func methodTestSuggestedFilename(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as! [Any]
        guard let taskJsonString = args[0] as? String,
              let contentDisposition = args[1] as? String,
              let task = taskFrom(jsonString: taskJsonString) else {
            result("")
            return
        }
        let resultTask = taskWithSuggestedFilenameFromResponseHeaders(task: task, responseHeaders: ["Content-Disposition" : contentDisposition], unique: true)
        result(resultTask.filename)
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

    /// Resume a paused LogicalTask
    private func methodResumeLogicalTask(call: FlutterMethodCall, result: @escaping FlutterResult) async {
        guard let args = call.arguments as? [Any],
              let taskJsonString = args.first as? String else {
            postResult(result: result, value: false)
            return
        }
        let notificationConfigJsonString = args.count > 1 ? args[1] as? String : nil
        let ok = await LogicalTaskManager.shared.resume(
            taskJsonString: taskJsonString,
            notificationConfigJsonString: notificationConfigJsonString
        )
        postResult(result: result, value: ok)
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
                if isLogicalTask(task: task) {
                    _ = await LogicalTaskManager.shared.cancel(taskId: task.taskId)
                    break
                }
                let urlSessionTaskToCancel = await UrlSessionDelegate.getAllUrlSessionTasks().first(where: {
                    guard let taskInUrlSessionTask = getTaskFrom(urlSessionTask: $0) else { return false }
                    return taskInUrlSessionTask.taskId == task.taskId
                })
                urlSessionTaskToCancel?.cancel()
                ParallelDownloader.getDownload(for: task.taskId)?.cancelTask()
                
            case "cancel_inactive_action":
                if isLogicalTask(task: task) {
                    _ = await LogicalTaskManager.shared.cancel(taskId: task.taskId)
                    break
                }
                processStatusUpdate(task: task, status: .canceled)
                
            case "resume_action":
                if isLogicalTask(task: task) {
                    _ = await LogicalTaskManager.shared.resume(
                        taskJsonString: taskAsJsonString,
                        notificationConfigJsonString: userInfo["notificationConfig"] as? String
                    )
                    break
                }
                UrlSessionDelegate.createUrlSession()
                let hasActiveSessionTask = await UrlSessionDelegate.getUrlSessionTaskWithId(taskId: task.taskId) != nil
                let isHeldInQueue = await BDPlugin.currentHoldingQueue()?.isEnqueued(task.taskId) ?? false
                let isAlreadyActive = hasActiveSessionTask
                    || ParallelDownloader.getDownload(for: task.taskId) != nil
                    || isHeldInQueue
                if isAlreadyActive {
                    os_log("TaskId %@ is already active; ignoring duplicate resume", log: log, type: .info, task.taskId)
                    break
                }
                let resumeDataAsBase64String = NativeStore.shared.getResumeData(taskId: task.taskId)?.data ?? ""
                if resumeDataAsBase64String.isEmpty {
                    os_log("Resume data for taskId %@ no longer available: restarting", log: log, type: .info, task.taskId)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    _Concurrency.Task {
                        let notificationConfigString = userInfo["notificationConfig"] as? String
                        if let hq = BDPlugin.currentHoldingQueue() {
                            BDPlugin.clearTaskCanResume(taskId: task.taskId, completeWaitersWith: false)
                            NativeStore.shared.deletePausedTask(taskId: task.taskId)
                            NativeStore.shared.deleteResumeData(taskId: task.taskId)
                            await hq.add(
                                item: EnqueueItem(
                                    task: task,
                                    notificationConfigJsonString: notificationConfigString,
                                    resumeDataAsBase64String: resumeDataAsBase64String
                                ),
                                beforeAdvance: {
                                    processStatusUpdate(task: task, status: .enqueued)
                                }
                            )
                        } else if await BDPlugin.instance.doEnqueue(
                            taskJsonString: taskAsJsonString,
                            notificationConfigJsonString: notificationConfigString,
                            resumeDataAsBase64String: resumeDataAsBase64String
                        ) == false {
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
                                if let directoryUri = uriFromStringValue(maybePacked: task.directory),
                                   let resolvedDirUrl = decodeToFileUrl(uri: directoryUri),
                                   let resolvedFileUrl = resolvedFileUrl,
                                   !isFileURL(resolvedFileUrl, within: resolvedDirUrl) {
                                    os_log("Refusing to open notification file outside task directoryUri: %@", log: log, type: .error, resolvedFileUrl.path)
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
