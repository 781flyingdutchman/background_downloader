//
//  UrlSessionDelegate.swift
//  background_downloader
//
//  Created by Bram on 11/12/23.
//

import Foundation
import os.log


public class UrlSessionDelegate : NSObject, URLSessionDelegate, URLSessionDownloadDelegate, URLSessionDataDelegate {
    
    static let instance = UrlSessionDelegate()
    private static let sessionLock = NSLock()
    private static let backgroundHandlerLock = NSLock()
    private static let pendingBackgroundCallbacksGroup = DispatchGroup()
    static var urlSession: URLSession?
    public static var sessionIdentifier = "com.bbflight.background_downloader.Downloader"
    public static var backgroundCompletionHandler: (() -> Void)?

    static func setBackgroundCompletionHandler(_ handler: @escaping () -> Void) {
        backgroundHandlerLock.withLock {
            backgroundCompletionHandler = handler
        }
    }

    static func enterPendingBackgroundCallback() {
        pendingBackgroundCallbacksGroup.enter()
    }

    static func leavePendingBackgroundCallback() {
        pendingBackgroundCallbacksGroup.leave()
    }
    
    //MARK: URLSessionTaskDelegate
    
    /// Called before the task starts, and may continue, cancel or modify the original request, based on native callbacks in the [TaskOptions] of the task
    public func urlSession(_ session: URLSession, task: URLSessionTask, willBeginDelayedRequest request: URLRequest) async -> (URLSession.DelayedRequestDisposition, URLRequest?) {
        return await TaskCoordinator.shared.onWillBeginDelayedRequest(urlSessionTask: task, request: request)
    }

    /// Intercepts HTTP redirects to block non-HTTP(S) schemes, refuse HTTPS -> HTTP downgrades,
    /// and strip custom authentication headers on cross-origin redirects.
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextUrl = request.url,
              let nextScheme = nextUrl.scheme?.lowercased(),
              (nextScheme == "http" || nextScheme == "https"),
              let nextHost = nextUrl.host,
              !nextHost.isEmpty
        else {
            os_log("Blocking redirect to invalid or non-HTTP(S) URL", log: log, type: .info)
            completionHandler(nil)
            return
        }
        let previousUrl = response.url ?? task.originalRequest?.url
        if let prevScheme = previousUrl?.scheme?.lowercased(),
           prevScheme == "https" && nextScheme == "http" {
            os_log("Blocking HTTPS to HTTP downgrade redirect", log: log, type: .info)
            completionHandler(nil)
            return
        }
        var sanitizedRequest = request
        if let prevUrl = previousUrl, !isSameOrigin(prevUrl, nextUrl) {
            if let allHeaders = sanitizedRequest.allHTTPHeaderFields {
                for key in allHeaders.keys where !isRedirectSafeHeader(key) {
                    sanitizedRequest.setValue(nil, forHTTPHeaderField: key)
                }
            }
        }
        completionHandler(sanitizedRequest)
    }
    
    /// Handle task completion
    ///
    /// DownloadTasks handle task completion in the :didFinishDownloadingTo function, so for download tasks
    /// we only process status updates if there was an error.
    /// For other tasks we handle error, or send .complete
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let uploader = ActiveTransferRegistry.shared.takeUploader(forSessionTaskId: task.taskIdentifier) {
            try? FileManager.default.removeItem(at: uploader.outputFileUrl())
        }
        ActiveTransferRegistry.shared.notifySessionTaskCompleted(taskIdentifier: task.taskIdentifier)

        guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: task) else {
            return
        }
        let bgdTask = resolved.task
        let gen = resolved.generation

        if resolved.isSentinel {
            if let error {
                let nsError = error as NSError
                if nsError.code == NSURLErrorCancelled {
                    return
                }
                let exceptionType: ExceptionType = nsError.code == NSURLErrorTimedOut ? .connection : .general
                TaskCoordinator.shared.completeTransferSync(
                    task: bgdTask,
                    generation: gen,
                    status: .failed,
                    taskException: TaskException(
                        type: exceptionType,
                        httpResponseCode: -1,
                        description: error.localizedDescription
                    ),
                    notificationConfigJson: resolved.notificationConfigJson,
                    suppressRetry: true
                )
            }
            return
        }

        if let error {
            TaskCoordinator.shared.handleTransferStartedSync(resolved: resolved, emitRunningEvents: false)
            let nsError = error as NSError
            let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            let errorCode = nsError.code

            if errorCode == NSURLErrorCancelled {
                if let resumeData {
                    os_log("Paused task with id %@", log: log, type: .info, bgdTask.taskId)
                    TaskCoordinator.shared.completeTransferSync(
                        task: bgdTask,
                        generation: gen,
                        status: .paused,
                        notificationConfigJson: resolved.notificationConfigJson,
                        resumeData: resumeData,
                        suppressRetry: true
                    )
                } else {
                    os_log("Canceled task with id %@", log: log, type: .info, bgdTask.taskId)
                    TaskCoordinator.shared.completeTransferSync(
                        task: bgdTask,
                        generation: gen,
                        status: .canceled,
                        notificationConfigJson: resolved.notificationConfigJson,
                        suppressRetry: true
                    )
                }
                return
            }

            if errorCode == NSURLErrorTimedOut {
                os_log("Task with id %@ timed out", log: log, type: .info, bgdTask.taskId)
                TaskCoordinator.shared.completeTransferSync(
                    task: bgdTask,
                    generation: gen,
                    status: .failed,
                    taskException: TaskException(type: .connection, httpResponseCode: -1, description: error.localizedDescription),
                    notificationConfigJson: resolved.notificationConfigJson,
                    resumeData: resumeData
                )
            } else {
                os_log("Error for taskId %@: %@", log: log, type: .error, bgdTask.taskId, error.localizedDescription)
                TaskCoordinator.shared.completeTransferSync(
                    task: bgdTask,
                    generation: gen,
                    status: .failed,
                    taskException: TaskException(type: .general, httpResponseCode: -1, description: error.localizedDescription),
                    notificationConfigJson: resolved.notificationConfigJson,
                    resumeData: resumeData
                )
            }
            return
        }

        os_log("Finished task with id %@", log: log, type: .info, bgdTask.taskId)
        if isUploadTask(task: bgdTask) {
            TaskCoordinator.shared.handleTransferStartedSync(resolved: resolved, emitRunningEvents: false)
            let responseStatusCode = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            let responseStatusDescription = HTTPURLResponse.localizedString(forStatusCode: responseStatusCode)
            let responseHeaders = (task.response as? HTTPURLResponse)?.allHeaderFields
            let responseBody = ActiveTransferRegistry.shared.takeResponseBodyString(
                taskId: bgdTask.taskId,
                generation: gen
            )
            let (mimeType, charSet) = ActiveTransferRegistry.shared.takeMimeAndCharSet(
                taskId: bgdTask.taskId,
                generation: gen
            )
            let taskException = TaskException(
                type: .httpResponse,
                httpResponseCode: responseStatusCode,
                description: responseStatusDescription
            )
            let finalStatus: TaskStatus = (200...206).contains(responseStatusCode)
                ? .complete
                : responseStatusCode == 404
                ? .notFound
                : .failed
            TaskCoordinator.shared.completeTransferSync(
                task: bgdTask,
                generation: gen,
                status: finalStatus,
                taskException: taskException,
                responseBody: responseBody,
                responseHeaders: responseHeaders,
                responseStatusCode: responseStatusCode,
                mimeType: mimeType,
                charSet: charSet,
                notificationConfigJson: resolved.notificationConfigJson
            )
        }
    }
    
    //MARK: URLSessionDownloadTaskDelegate
    
    /// Process taskdelegate progress update for download task
    ///
    /// If the task requires progress updates, provides these at a reasonable interval
    /// If this is the first update for this file, also emits a 'running' status update
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: downloadTask) else { return }
        var task = resolved.task
        let gen = resolved.generation
        TaskCoordinator.shared.handleTransferStartedSync(resolved: resolved, emitRunningEvents: true)

        let initialProcessed = ActiveTransferRegistry.shared.readState(taskId: task.taskId, generation: gen) {
            $0?.initialResponseDataProcessed == true
        }
        if !initialProcessed {
            if let response = downloadTask.response as? HTTPURLResponse {
                ActiveTransferRegistry.shared.withState(taskId: task.taskId, generation: gen) { state in
                    state.initialResponseDataProcessed = true
                }
                let (filename, uri) = isUriTask(task: task)
                    ? unpack(packedString: task.filename)
                    : (filename: task.filename, uri: nil)
                if filename == "?" {
                    if uri == nil {
                        let newTask = taskWithSuggestedFilenameFromResponseHeaders(task: task, responseHeaders: response.allHeaderFields)
                        if newTask.filename != task.filename {
                            TaskCoordinator.shared.updateModifiedTaskSync(newTask, generation: gen)
                            task = newTask
                        }
                    } else {
                        let suggestedFilename = suggestFilename(responseHeaders: response.allHeaderFields, urlString: task.url)
                        let safeSuggested = suggestedFilename.isEmpty ? String(UInt32.random(in: 1...UInt32.max)) : suggestedFilename
                        let packed = pack(filename: safeSuggested, uri: uri!)
                        let newTask = task.copyWith(filename: packed)
                        TaskCoordinator.shared.updateModifiedTaskSync(newTask, generation: gen)
                        task = newTask
                    }
                }
                extractContentType(responseHeaders: response.allHeaderFields, task: task, generation: gen)
                var resolvedContentLength = totalBytesExpectedToWrite
                if resolvedContentLength == -1 {
                    let contentLength = getContentLength(responseHeaders: response.allHeaderFields, task: task)
                    if contentLength != -1 {
                        resolvedContentLength = contentLength
                        ActiveTransferRegistry.shared.withState(taskId: task.taskId, generation: gen) { state in
                            state.contentLengthOverride = contentLength
                        }
                    }
                }
                if insufficientSpace(contentLength: resolvedContentLength) {
                    TaskCoordinator.shared.handleInsufficientSpaceSync(
                        task: task,
                        generation: gen,
                        notificationConfigJson: resolved.notificationConfigJson,
                        downloadTask: downloadTask
                    )
                    return
                }
                if task.allowPause {
                    let acceptRangesHeader = response.value(forHTTPHeaderField: "Accept-Ranges")
                    let taskCanResume = acceptRangesHeader?.lowercased() == "bytes" || response.statusCode == 206
                    processCanResume(task: task, taskCanResume: taskCanResume)
                }
            }
        }
        let contentLength: Int64 = ActiveTransferRegistry.shared.withState(taskId: task.taskId, generation: gen) { state in
            let l = totalBytesExpectedToWrite != -1 ? totalBytesExpectedToWrite : (state.contentLengthOverride ?? -1)
            if l > 0 {
                state.remainingBytesToDownload = max(0, l - totalBytesWritten)
            } else {
                state.remainingBytesToDownload = nil
            }
            return l
        }
        updateProgress(task: task, generation: gen, totalBytesExpected: contentLength, totalBytesDone: totalBytesWritten)
    }
    
    /// Process taskdelegate progress update for upload task
    ///
    /// If the task requires progress updates, provide these at a reasonable interval
    /// If this is the first update for this file, also emit a 'running' status update
    public func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: task) else { return }
        TaskCoordinator.shared.handleTransferStartedSync(resolved: resolved, emitRunningEvents: true)
        updateProgress(
            task: resolved.task,
            generation: resolved.generation,
            totalBytesExpected: totalBytesExpectedToSend,
            totalBytesDone: totalBytesSent
        )
    }
    
    /// Process end of downloadTask sent by the urlSession.
    ///
    /// If successful, (over)write file to final destination per Task info
    ///
    /// Note: iOS deletes the temporary file at `location` immediately when this method returns,
    /// so all file moves and error body reads MUST remain synchronous inside this method.
    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: downloadTask),
              let response = downloadTask.response as? HTTPURLResponse
        else {
            os_log("Could not find task associated urlSessionTask %d, or did not get HttpResponse", log: log, type: .info, downloadTask.taskIdentifier)
            return
        }
        var task = resolved.task
        let gen = resolved.generation
        TaskCoordinator.shared.handleTransferStartedSync(resolved: resolved, emitRunningEvents: false)
        let responseHeaders = response.allHeaderFields
        var (mimeType, charSet) = ActiveTransferRegistry.shared.takeMimeAndCharSet(taskId: task.taskId, generation: gen)
        if mimeType == nil && charSet == nil {
            extractContentType(responseHeaders: responseHeaders, task: task, generation: gen)
            (mimeType, charSet) = ActiveTransferRegistry.shared.takeMimeAndCharSet(taskId: task.taskId, generation: gen)
        }
        let notificationConfigJson = resolved.notificationConfigJson
        if response.statusCode == 404 {
            let responseBody = readFile(url: location, maxBytes: UrlSessionDelegate.maxErrorBodyBytes)
            TaskCoordinator.shared.completeTransferSync(
                task: task,
                generation: gen,
                status: .notFound,
                responseBody: responseBody,
                responseHeaders: responseHeaders,
                responseStatusCode: response.statusCode,
                mimeType: mimeType,
                charSet: charSet,
                notificationConfigJson: notificationConfigJson
            )
            return
        }
        if !(200...206).contains(response.statusCode) {
            os_log("TaskId %@ returned response code %d", log: log, type: .info, task.taskId, response.statusCode)
            let responseBody = readFile(url: location, maxBytes: UrlSessionDelegate.maxErrorBodyBytes)
            let exception = TaskException(
                type: .httpResponse,
                httpResponseCode: response.statusCode,
                description: responseBody?.isEmpty == false ? responseBody! : HTTPURLResponse.localizedString(forStatusCode: response.statusCode)
            )
            TaskCoordinator.shared.completeTransferSync(
                task: task,
                generation: gen,
                status: .failed,
                taskException: exception,
                notificationConfigJson: notificationConfigJson
            )
            return
        }
        do {
            var finalStatus = TaskStatus.failed
            var taskException: TaskException? = nil
            var responseBody: String? = nil
            defer {
                TaskCoordinator.shared.completeTransferSync(
                    task: task,
                    generation: gen,
                    status: finalStatus,
                    taskException: taskException,
                    responseBody: responseBody,
                    responseHeaders: responseHeaders,
                    responseStatusCode: response.statusCode,
                    mimeType: mimeType,
                    charSet: charSet,
                    notificationConfigJson: notificationConfigJson
                )
            }
            if (isDownloadTask(task: task)) {
                // Determine directoryUri and fileUrl based on URI mode or filepath mode
                var directoryUrl: URL?
                var fileUrl: URL?
                
                // filename field can contain filename and/or a file url (if already started)
                let unpackedFilename = isUriTask(task: task)
                    ? unpack(packedString: task.filename)
                    : (filename: task.filename, uri: nil)
                var resolvedFilename = unpackedFilename.filename ?? ""
                if resolvedFilename == "?" {
                    if isUriTask(task: task) {
                        resolvedFilename = suggestFilename(responseHeaders: responseHeaders, urlString: task.url)
                    } else {
                        let newTask = taskWithSuggestedFilenameFromResponseHeaders(task: task, responseHeaders: responseHeaders)
                        if newTask.filename != task.filename {
                            task = newTask
                            resolvedFilename = newTask.filename
                        }
                    }
                }
                let sanitized = sanitizeFilename(resolvedFilename)
                let filename = sanitized.isEmpty ? String(UInt32.random(in: 1...UInt32.max)) : sanitized
                if !isUriTask(task: task) && task.filename == "?" {
                    task = task.copyWith(filename: filename)
                }
                fileUrl = unpackedFilename.uri
                // directory may contain a path or a Uri representing the full destination directory
                if let directoryUri = uriFromStringValue(maybePacked: task.directory) {
                    // URI mode
                    let uri = decodeToFileUrl(uri: directoryUri)
                    guard let uri = uri else {
                        os_log("Invalid directory URI (could not convert bookmark): %@", log: log, type: .error, directoryUri.absoluteString)
                        taskException = TaskException(type: .fileSystem, httpResponseCode: -1,
                                                      description: "Invalid directory URI (could not convert bookmark): %@ \(directoryUri.absoluteString)")
                        return
                    }
                    guard uri.isFileURL else {
                        os_log("Invalid directory URI (not a file URL): %@", log: log, type: .error, uri.absoluteString)
                        taskException = TaskException(type: .fileSystem, httpResponseCode: -1,
                                                      description: "Invalid directory URI (not a file URL): \(uri.absoluteString)")
                        return
                    }
                    directoryUrl = uri
                    fileUrl = uri.appendingPathComponent(filename)
                    // store the full Uri in the task.filename so it can be retrieved
                    let newTask = task.copyWith(filename: pack(filename: filename, uri: fileUrl!))
                    task = newTask
                } else {
                    // Filepath mode
                    directoryUrl = try directoryForTask(task: task)
                    fileUrl = directoryUrl?.appendingPathComponent(filename)
                }
                
                // Guard against directoryUri or fileUrl being nil
                guard let directoryUri = directoryUrl, var fileUrl = fileUrl else {
                    os_log("Could not determine directory Uri or file Uri", log: log, type: .error)
                    taskException = TaskException(type: .fileSystem, httpResponseCode: -1,
                                                  description: "Could not determine directory or file Uri")
                    return
                }

                // Verify resolved destination file stays strictly within target directory
                if task.baseDirectory != BaseDirectory.root.rawValue || uriFromStringValue(maybePacked: task.directory) != nil {
                    guard isFileURL(fileUrl, within: directoryUri) else {
                        os_log("Destination file escapes target directory: %@", log: log, type: .error, fileUrl.path)
                        taskException = TaskException(
                            type: .fileSystem,
                            httpResponseCode: -1,
                            description: "Destination file escapes target directory"
                        )
                        return
                    }
                }
                
                do {
                    try withSecurityScopedAccess(to: directoryUri) {
                        if !FileManager.default.fileExists(atPath: directoryUri.path) {
                            try FileManager.default.createDirectory(at: directoryUri, withIntermediateDirectories: true)
                        }
                        
                        if FileManager.default.fileExists(atPath: fileUrl.path) {
                            try FileManager.default.removeItem(at: fileUrl)
                        }
                        
                        try FileManager.default.moveItem(at: location, to: fileUrl)
                        
                        do {
                            if UserDefaults.standard.bool(forKey: BDPlugin.keyConfigExcludeFromCloudBackup)
                            {
                                try fileUrl.setCloudBackup(exclude: true)
                                os_log("Excluded from iCloud backup: %@", log: log, type: .info, fileUrl.path)
                            }
                        } catch {
                            os_log("Could not exclude from iCloud backup: %@ - %@", log: log, type: .info, fileUrl.path, error.localizedDescription)
                        }
                    }
                    finalStatus = TaskStatus.complete
                    
                } catch {
                    os_log("File operation failed: %@", log: log, type: .error, error.localizedDescription)
                    taskException = TaskException(type: .fileSystem, httpResponseCode: -1, description: "File operation failed: \(error.localizedDescription)")
                    return
                }
            } else {
                // this is a DataTask, so we read the file as the responseBody
                responseBody = readFile(url: location, maxBytes: UrlSessionDelegate.maxResponseBodyBytes)
                try? FileManager.default.removeItem(at: location);
                finalStatus = .complete
            }
        } catch {
            os_log("Uncaught file download error for taskId %@ and file %@: %@", log: log, type: .error, task.taskId, task.filename, error.localizedDescription)
        }
    }
    
    //MARK: URLSessionDataDelegate
    
    static let maxErrorBodyBytes = 256 * 1024 // 256 KB
    static let maxResponseBodyBytes = 10 * 1024 * 1024 // 10 MB

    /// Collects incoming data following a file upload, by appending the data block to a static dictionary keyed by taskId
    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: dataTask) else {
            return
        }
        ActiveTransferRegistry.shared.appendResponseBodyData(
            taskId: resolved.task.taskId,
            generation: resolved.generation,
            data: data,
            maxBytes: UrlSessionDelegate.maxResponseBodyBytes
        )
    }
    
    //MARK: URLSessionDelegate
    
    /// Upon completion of download of all files, call the completion handler
    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard session.configuration.identifier == UrlSessionDelegate.sessionIdentifier else {
            os_log("No identifier match in urlSessionDidFinishEvents", log: log, type: .info)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let waitResult = UrlSessionDelegate.pendingBackgroundCallbacksGroup.wait(timeout: .now() + .seconds(25))
            if waitResult == .timedOut {
                os_log("Timed out waiting for pending background callbacks before calling backgroundCompletionHandler", log: log, type: .info)
            }
            DispatchQueue.main.async {
                let handler: (() -> Void)? = UrlSessionDelegate.backgroundHandlerLock.withLock {
                    let h = UrlSessionDelegate.backgroundCompletionHandler
                    UrlSessionDelegate.backgroundCompletionHandler = nil
                    return h
                }
                guard let handler else {
                    os_log("No handler in urlSessionDidFinishEvents", log: log, type: .info)
                    return
                }
                handler()
            }
        }
    }
    
    //MARK: Helpers
    
    /// Read up to `maxBytes` of a file to a UTF-8 String (lossily decoding invalid bytes), or nil if unable
    private func readFile(url: URL, maxBytes: Int = maxResponseBodyBytes) -> String? {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer {
                try? handle.close()
            }
            let data = try handle.read(upToCount: maxBytes) ?? Data()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return nil
        }
    }
    
    //MARK: UrlSession and related Task helpers
    
    /// Applies shared timeout and proxy configuration to `config`.
    private static func applyConfiguredSessionSettings(to config: URLSessionConfiguration, logSettings: Bool) {
        let defaults = UserDefaults.standard
        let storedTimeoutIntervalForResource = defaults.double(forKey: BDPlugin.keyConfigResourceTimeout) // seconds
        let timeOutIntervalForResource = storedTimeoutIntervalForResource > 0 ? storedTimeoutIntervalForResource : BDPlugin.defaultResourceTimeout
        config.timeoutIntervalForResource = timeOutIntervalForResource
        let storedTimeoutIntervalForRequest = defaults.double(forKey: BDPlugin.keyConfigRequestTimeout) // seconds
        let timeoutIntervalForRequest = storedTimeoutIntervalForRequest > 0 ? storedTimeoutIntervalForRequest : BDPlugin.defaultRequestTimeout
        config.timeoutIntervalForRequest = timeoutIntervalForRequest
        let proxyAddress = defaults.string(forKey: BDPlugin.keyConfigProxyAdress)
        let proxyPort = defaults.integer(forKey: BDPlugin.keyConfigProxyPort)
        if let address = proxyAddress, !address.isEmpty, (1...65535).contains(proxyPort) {
            config.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable: true,
                kCFNetworkProxiesHTTPProxy: address,
                kCFNetworkProxiesHTTPPort: proxyPort,
                "HTTPSEnable": true,
                "HTTPSProxy": address,
                "HTTPSPort": proxyPort
            ]
            if logSettings {
                os_log("Using proxy %@:%d for all tasks", log: log, type: .info, address, proxyPort)
            }
        } else if logSettings {
            os_log("Not using proxy for any task", log: log, type: .info)
        }
        if logSettings {
            os_log("timeoutIntervalForResource = %d seconds", log: log, type: .info, Int(timeOutIntervalForResource))
            os_log("timeoutIntervalForRequest = %d seconds", log: log, type: .info, Int(timeoutIntervalForRequest))
        }
    }

    /// Creates a urlSession
    ///
    /// Configures defaultResourceTimeout, defaultRequestTimeout and proxy based on configuration parameters,
    /// or defaults
    static func createUrlSession() -> Void {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if UrlSessionDelegate.urlSession != nil {
            return
        }
        let config = URLSessionConfiguration.background(withIdentifier: UrlSessionDelegate.sessionIdentifier)
        applyConfiguredSessionSettings(to: config, logSettings: true)
        UrlSessionDelegate.urlSession = URLSession(configuration: config, delegate: UrlSessionDelegate.instance, delegateQueue: nil)
    }

    /// Creates a foreground ephemeral `URLSession` sharing the plugin's timeout, proxy, and redirect delegate
    /// settings (used for HEAD probes in `ParallelDownloader`, since background `URLSession` forbids
    /// completion-handler data tasks).
    static func createConfiguredForegroundSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        applyConfiguredSessionSettings(to: config, logSettings: false)
        return URLSession(configuration: config, delegate: UrlSessionDelegate.instance, delegateQueue: nil)
    }
    
    /// Return all tasks in this urlSession
    static func getAllTasks() async -> [Task] {
        UrlSessionDelegate.createUrlSession()
        guard let urlSessionTasks = await UrlSessionDelegate.urlSession?.allTasks else { return [] }
        return urlSessionTasks
            .filter { $0.state != .canceling }
            .compactMap { urlTask in
                guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask), !resolved.isSentinel else {
                    return nil
                }
                return resolved.task
            }
    }
    
    /// Return the active task with this taskId, or nil
    static func getTaskWithId(taskId: String) async -> Task? {
        return await getAllTasks().first(where: { $0.taskId == taskId })
    }
    
    /// Return all urlSessionsTasks in this urlSession
    static func getAllUrlSessionTasks(group: String? = nil) async -> [URLSessionTask] {
        UrlSessionDelegate.createUrlSession()
        if (group == nil) {
            guard let urlSessionTasks = await UrlSessionDelegate.urlSession?.allTasks else { return [] }
            return urlSessionTasks
        }
        guard let urlSessionTasks = await UrlSessionDelegate.urlSession?.allTasks else { return [] }
        let urlSessionTasksInGroup = urlSessionTasks.filter({
            guard let task = getTaskFrom(urlSessionTask: $0) else { return false }
            return task.group == group
        })
        return urlSessionTasksInGroup
    }
    
    /// Return the urlSessionTask matching this taskId, or nil
    static func getUrlSessionTaskWithId(taskId: String) async -> URLSessionTask? {
        guard let urlSessionTask = await getAllUrlSessionTasks().first(where: {
            guard let task = getTaskFrom(urlSessionTask: $0) else { return false }
            return task.taskId == taskId
        }) else { return nil }
        return urlSessionTask
    }
    
    /// Returns a `task` that may be modified through callbacks, and a bool to indicate that the task was modified.
    ///
    /// Callbacks would be attached to the task via its `Task.options` property, and if
    /// present will be invoked by starting a taskDispatcher on a background isolate, then
    /// sending the callback request via the MethodChannel.
    ///
    /// First test is for auth refresh (the onAuth callback), then the onStart callback. Both
    /// callbacks run in a Dart isolate, and may return a modified task, which will be used
    /// for the actual task execution.
    func getModifiedTask(task: Task) async -> (Task, Bool) {
        var authTask: Task?
        var taskWasModified: Bool = false
        if let auth = task.options?.auth {
            // Refresh token if needed
            if auth.isTokenExpired() && auth.hasOnAuthCallback() == true {
                if let refreshedTask = await invokeOnAuthCallback(task: task) {
                    authTask = task.copyWith(
                        url: refreshedTask.url,
                        urls: refreshedTask.urls,
                        headers: refreshedTask.headers,
                        options: refreshedTask.options ?? task.options
                    )
                    taskWasModified = true
                }
            }
            authTask = authTask ?? task // Either original or newly authorized
            guard let newAuth = authTask?.options?.auth else { return (authTask ?? task, taskWasModified) }
            // Insert query parameters and headers
            taskWasModified = true
            let queryParams = newAuth.getExpandedAccessQueryParams()
            let uri = newAuth.addOrUpdateQueryParams(
                url: authTask!.url,
                queryParams: queryParams
            )
            let updatedUrls = authTask!.urls?.map { chunkUrl in
                newAuth.addOrUpdateQueryParams(url: chunkUrl, queryParams: queryParams)?.absoluteString ?? chunkUrl
            }
            var headers = authTask!.headers
            headers.merge(newAuth.getExpandedAccessHeaders()) { (_, new) in new }
            authTask = authTask!.copyWith(url: uri?.absoluteString ?? authTask!.url, urls: updatedUrls, headers: headers)
        }
        authTask = authTask ?? task
        guard task.options?.hasOnStartCallback() == true else { return (authTask!, taskWasModified) }
        // onStart callback
        if let modifiedTask = await invokeOnTaskStartCallback(task: authTask!) {
            let mergedTask = authTask!.copyWith(
                url: modifiedTask.url,
                urls: modifiedTask.urls,
                headers: modifiedTask.headers
            )
            return (mergedTask, true)
        }
        return (authTask!, taskWasModified)
    }
}
