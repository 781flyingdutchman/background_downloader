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
        if NativeScheduled.logicalSentinelTaskId(from: task.taskDescription) != nil {
            await NativeScheduled.handleLogicalSentinelWake(urlSessionTask: task)
            return (.cancel, nil)
        }
        guard let bgdTask = getTaskFrom(urlSessionTask: task)
        else {
            return (.continueLoading, nil)
        }
        if !(await NativeRetry.handleDelayedTaskStart(urlSessionTask: task, task: bgdTask)) {
            return (.cancel, nil)
        }
        if !(await NativeScheduled.handleDelayedTaskStart(urlSessionTask: task, task: bgdTask)) {
            return (.cancel, nil)
        }
        let expectedAllowsCellular = !taskRequiresWiFi(task: bgdTask)
        let wifiChanged = request.allowsCellularAccess != expectedAllowsCellular
        // check & process beforeTaskStartCallback and cancel the task if returned value is not nil
        if bgdTask.options?.hasBeforeStartCallback() == true {
            if let statusUpdate = await invokeBeforeTaskStartCallback(task: bgdTask) {
                os_log("TaskId %@ interrupted by beforeTaskStart callback", log: log, type: .info, bgdTask.taskId)
                BDPlugin.propertyLock.withLock( {
                    _ = BDPlugin.taskIdsProgrammaticallyCanceledBeforeStart.insert(bgdTask.taskId)
                })
                processStatusUpdate(task: bgdTask,
                                    status: statusUpdate.taskStatus,
                                    taskException: statusUpdate.exception,
                                    responseBody: statusUpdate.responseBody,
                                    responseHeaders: statusUpdate.responseHeaders,
                                    responseStatusCode: statusUpdate.responseStatusCode)
                return (.cancel, nil)
            }
        }
        // check & process onStartCallback and Auth options
        guard bgdTask.options?.hasOnStartCallback() == true || bgdTask.options?.auth != nil
        else {
            if wifiChanged {
                var updatedRequest = request
                updatedRequest.allowsCellularAccess = expectedAllowsCellular
                return (.useNewRequest, updatedRequest)
            }
            return (.continueLoading, nil)
        }
        let (newTask, taskWasModified) = await getModifiedTask(task: bgdTask) // processes both onStart and onAuth
        if !taskWasModified {
            return (.continueLoading, nil)
        }
        storeModifiedTask(task: newTask)
        // modify the request, copying the unmodified data from the original request
        guard let url = validateUrl(newTask)
        else {
            os_log("Invalid url in modified task", log: log, type: .info)
            return (.continueLoading, nil)
        }
        var newRequest = URLRequest(url: url)
        // Copy system/upload headers that were not originally in bgdTask.headers,
        // then apply all headers from newTask.headers (allowing updates and removals)
        let originalTaskHeaderKeys = Set(bgdTask.headers.keys.map { $0.lowercased() })
        if let existingHeaders = request.allHTTPHeaderFields {
            for (key, value) in existingHeaders where !originalTaskHeaderKeys.contains(key.lowercased()) {
                newRequest.setValue(value, forHTTPHeaderField: key)
            }
        }
        for (key, value) in newTask.headers {
            if !isUploadTask(task: newTask) ||
                (key.lowercased() != "range" && key.lowercased() != "content-disposition") {
                newRequest.setValue(value, forHTTPHeaderField: key)
            }
        }
        newRequest.httpMethod = request.httpMethod
        newRequest.httpBody = request.httpBody
        newRequest.allowsCellularAccess = !taskRequiresWiFi(task: newTask)
        return (URLSession.DelayedRequestDisposition.useNewRequest, newRequest)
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
        if NativeScheduled.logicalSentinelTaskId(from: task.taskDescription) != nil {
            NativeScheduled.handleLogicalSentinelCompleted(urlSessionTask: task, error: error)
            return
        }
        guard let bgdTask = getTaskFrom(urlSessionTask: task) else { // refers to "our" task, not a URLSessionTask
            os_log("Could not find task related to urlSessionTask %d", log: log, type: .error, task.taskIdentifier)
            return
        }
        let multipartUploader = BDPlugin.propertyLock.withLock {
            BDPlugin.uploaderForUrlSessionTaskIdentifier.removeValue(forKey: task.taskIdentifier)
        }
        if let uploader = multipartUploader {
            try? FileManager.default.removeItem(at: uploader.outputFileUrl())
        }
        if BDPlugin.propertyLock.withLock({
            BDPlugin.suppressedUrlSessionTaskIdentifiers.remove(task.taskIdentifier) != nil
        }) {
            return
        }
        BDPlugin.removeTempUploadFile(taskId: bgdTask.taskId)
        if let hq = BDPlugin.currentHoldingQueue() {
            _Concurrency.Task {
                await hq.taskFinished(bgdTask)
            }
        }
        if BDPlugin.propertyLock.withLock({
            BDPlugin.taskIdsProgrammaticallyCanceledBeforeStart.remove(bgdTask.taskId) != nil
        }) {
            // task was canceled before start and the
            // status update already generated, so clean up remaining per-task state and return
            BDPlugin.propertyLock.withLock {
                BDPlugin.initialResponseDataProcessed.remove(bgdTask.taskId)
                BDPlugin.responseBodyData.removeValue(forKey: bgdTask.taskId)
                BDPlugin.remainingBytesToDownload.removeValue(forKey: bgdTask.taskId)
                BDPlugin.tasksWithModifications.removeValue(forKey: bgdTask.taskId)
            }
            return
        }
        let responseStatusCode = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let responseStatusDescription = HTTPURLResponse.localizedString(forStatusCode: responseStatusCode)
        let responseHeaders = (task.response as? HTTPURLResponse)?.allHeaderFields
        let notificationConfig = getNotificationConfigFrom(urlSessionTask: task)
        let responseBody = getResponseBody(taskId: bgdTask.taskId)
        let taskWasProgramaticallyCanceledAfterStart = BDPlugin.propertyLock.withLock( {
            BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.remove(bgdTask.taskId) != nil
        })
        guard error == nil else {
            var notificationType = taskWasProgramaticallyCanceledAfterStart ? nil : NotificationType.error
            // handle the error if this task wasn't programatically cancelled (in which
            // case the error has been handled already)
            if !taskWasProgramaticallyCanceledAfterStart {
                NativeRetry.consumeFallbackIfNeeded(task: bgdTask)
                NativeScheduled.consumeFallbackIfNeeded(task: bgdTask)
                // check if we have resume data, and if so, process it
                let userInfo = (error! as NSError).userInfo
                let resumeData = userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                let errorCode = (error! as NSError).code
                let durableBytes = NativeRetry.extractResumeBytes(from: resumeData)
                    ?? BDPlugin.propertyLock.withLock { BDPlugin.progressInfo[bgdTask.taskId]?.lastTotalBytesDone }
                    ?? 0
                let willRetry = errorCode != NSURLErrorCancelled &&
                    NativeRetry.willRetryAfterFailure(task: bgdTask, durableBytes: durableBytes)
                let canResume = resumeData != nil && !willRetry && processResumeData(task: bgdTask, resumeData: resumeData!)
                let retryResumeBase64 = willRetry ? (resumeData?.base64EncodedString() ?? "") : ""
                // check different error codes
                if errorCode == NSURLErrorTimedOut {
                    os_log("Task with id %@ timed out", log: log, type: .info, bgdTask.taskId)
                    processStatusUpdate(task: bgdTask, status: .failed, taskException: TaskException(type: .connection, httpResponseCode: -1, description: error!.localizedDescription), retryResumeDataBase64: retryResumeBase64)
                    // replace the 'running' notification, unless the task will be retried
                    notificationType = willRetry ? nil : .error
                }
                else if errorCode == NSURLErrorCancelled {
                    // cancelled with resumedata implies 'pause'
                    if canResume {
                        os_log("Paused task with id %@", log: log, type: .info, bgdTask.taskId)
                        processStatusUpdate(task: bgdTask, status: .paused)
                        if isDownloadTask(task: bgdTask) {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                updateNotification(task: bgdTask, notificationType: .paused, notificationConfig: notificationConfig)
                            }
                        }
                        BDPlugin.propertyLock.withLock({
                            _ = BDPlugin.progressInfo.removeValue(forKey: bgdTask.taskId) // ensure .running update on resume
                            BDPlugin.initialResponseDataProcessed.remove(bgdTask.taskId)
                        })
                        return
                    }
                    // cancelled without resumedata implies 'cancel'
                    let isReEnqueuing = BDPlugin.propertyLock.withLock {
                        BDPlugin.tasksToReEnqueue.contains(bgdTask)
                    }
                    os_log("Canceled task with id %@", log: log, type: .info, bgdTask.taskId)
                    processStatusUpdate(task: bgdTask, status: .canceled)
                    notificationType = isReEnqueuing ? nil : .canceled
                }
                else {
                    os_log("Error for taskId %@: %@", log: log, type: .error, bgdTask.taskId, error!.localizedDescription)
                    processStatusUpdate(task: bgdTask, status: .failed, taskException: TaskException(type: .general, httpResponseCode: -1, description: error!.localizedDescription), retryResumeDataBase64: retryResumeBase64)
                    // replace the 'running' notification, unless the task will be retried
                    notificationType = bgdTask.retriesRemaining > 0 ? nil : .error
                }
            }
            if (isDownloadTask(task: bgdTask) || isUploadTask(task: bgdTask)) && notificationType != nil {
                updateNotification(task: bgdTask, notificationType: notificationType!, notificationConfig: notificationConfig)
            }
            return
        }
        // there was no error
        os_log("Finished task with id %@", log: log, type: .info, bgdTask.taskId)
        // if this is an upload task, send final TaskStatus (based on HTTP status code).
        // for download tasks, this is done in urlSession(downloadTask:, didFinishDownloadingTo:)
        if isUploadTask(task: bgdTask) {
            let taskException = TaskException(type: .httpResponse, httpResponseCode: responseStatusCode, description: responseStatusDescription)
            let finalStatus = (200...206).contains(responseStatusCode)
            ? TaskStatus.complete
            : responseStatusCode == 404
            ? TaskStatus.notFound
            : TaskStatus.failed
            if finalStatus != .failed || bgdTask.retriesRemaining == 0 {
                let notificationType = finalStatus == .complete ? NotificationType.complete : NotificationType.error
                updateNotification(task: bgdTask, notificationType: notificationType, notificationConfig: notificationConfig)
            }
            processStatusUpdate(task: bgdTask, status: finalStatus, taskException: taskException, responseBody: responseBody, responseHeaders: responseHeaders, responseStatusCode: responseStatusCode)
        }
    }
    
    //MARK: URLSessionDownloadTaskDelegate
    
    
    
    /// Process taskdelegate progress update for download task
    ///
    /// If the task requires progress updates, provides these at a reasonable interval
    /// If this is the first update for this file, also emits a 'running' status update
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        // task is var because the filename can be changed on the first 'didWriteData' call
        guard var task = getTaskFrom(urlSessionTask: downloadTask) else { return }
        let progressInfo = BDPlugin.propertyLock.withLock({
            BDPlugin.progressInfo[task.taskId]
        })
        if progressInfo == nil {
            NativeRetry.consumeFallbackIfNeeded(task: task)
            NativeScheduled.consumeFallbackIfNeeded(task: task)
            // first 'didWriteData' call, so send 'running' status update and show notification
            os_log("Starting/resuming taskId %@", log: log, type: .info, task.taskId)
            processStatusUpdate(task: task, status: TaskStatus.running)
            processProgressUpdate(task: task, progress: 0.0)
            BDPlugin.propertyLock.withLock({
                BDPlugin.progressInfo[task.taskId] = (lastProgressUpdateTime: 0, lastProgressValue: 0.0, lastTotalBytesDone: 0, lastNetworkSpeed: -1.0)
            })
            let notificationConfig = getNotificationConfigFrom(urlSessionTask: downloadTask)
            if (notificationConfig != nil) {
                updateNotification(task: task, notificationType: .running, notificationConfig: notificationConfig)
            }
        }
        if !BDPlugin.propertyLock.withLock({ BDPlugin.initialResponseDataProcessed.contains(task.taskId) }) {
            // response can be nil in cases when progressInfo is nil due to app resuming in foreground
            if let response = downloadTask.response as? HTTPURLResponse {
                BDPlugin.propertyLock.withLock( {
                    _ = BDPlugin.initialResponseDataProcessed.insert(task.taskId)
                })
                // get suggested filename if needed
                let (filename, uri) = isUriTask(task: task)
                    ? unpack(packedString: task.filename)
                    : (filename: task.filename, uri: nil)
                if filename == "?" {
                    if (uri == nil) {
                        let newTask = taskWithSuggestedFilenameFromResponseHeaders(task: task, responseHeaders: response.allHeaderFields)
                        if newTask.filename != task.filename {
                            storeModifiedTask(task: newTask)
                            task = newTask
                        }
                    } else {
                        let suggestedFilename = suggestFilename(responseHeaders: response.allHeaderFields, urlString: task.url)
                        let safeSuggested = suggestedFilename.isEmpty ? String(UInt32.random(in: 1...UInt32.max)) : suggestedFilename
                        let packed = pack(filename: safeSuggested, uri: uri!)
                        let newTask = task.copyWith(filename: packed)
                        storeModifiedTask(task: newTask)
                        task = newTask
                    }
                }
                extractContentType(responseHeaders: response.allHeaderFields, task: task)
                // obtain content length override, if needed and available
                var resolvedContentLength = totalBytesExpectedToWrite
                if resolvedContentLength == -1 {
                    let contentLength = getContentLength(responseHeaders: response.allHeaderFields, task: task)
                    if contentLength != -1 {
                        resolvedContentLength = contentLength
                        BDPlugin.propertyLock.withLock({
                            BDPlugin.tasksWithContentLengthOverride[task.taskId] = contentLength
                        })
                    }
                }
                // Check if there is enough space
                if insufficientSpace(contentLength: resolvedContentLength) {
                    let notProgrammaticallyCancelled = BDPlugin.propertyLock.withLock({
                        !BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.contains(task.taskId)
                    })
                    if notProgrammaticallyCancelled {
                        os_log("Error for taskId %@: Insufficient space to store the file to be downloaded", log: log, type: .error, task.taskId)
                        processStatusUpdate(task: task, status: .failed, taskException: TaskException(type: .fileSystem, httpResponseCode: -1, description: "Insufficient space to store the file to be downloaded for taskId \(task.taskId)"))
                        BDPlugin.propertyLock.withLock({
                            _ = BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.insert(task.taskId)
                        })
                        downloadTask.cancel()
                    }
                    return
                }
                // check if the task is resumable
                if task.allowPause {
                    // header lookup must be case-insensitive, and a partial
                    // response also implies the server accepts ranges
                    let httpResponse = downloadTask.response as? HTTPURLResponse
                    let acceptRangesHeader = httpResponse?.value(forHTTPHeaderField: "Accept-Ranges")
                    let taskCanResume = acceptRangesHeader == "bytes" || httpResponse?.statusCode == 206
                    processCanResume(task: task, taskCanResume: taskCanResume)
                    if taskCanResume {
                        BDPlugin.propertyLock.withLock({
                            _ = BDPlugin.taskIdsThatCanResume.insert(task.taskId)
                        })
                    }
                }
            }
        }
        let contentLength = BDPlugin.propertyLock.withLock({
            let l = totalBytesExpectedToWrite != -1 ? totalBytesExpectedToWrite : BDPlugin.tasksWithContentLengthOverride[task.taskId] ?? -1
            if l > 0 {
                BDPlugin.remainingBytesToDownload[task.taskId] = max(0, l - totalBytesWritten)
            } else {
                BDPlugin.remainingBytesToDownload.removeValue(forKey: task.taskId)
            }
            return l
        })
        updateProgress(task: task, totalBytesExpected: contentLength, totalBytesDone: totalBytesWritten)
    }
    
    /// Process taskdelegate progress update for upload task
    ///
    /// If the task requires progress updates, provide these at a reasonable interval
    /// If this is the first update for this file, also emit a 'running' status update
    public func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let urlSessionTask = task
        guard let task = getTaskFrom(urlSessionTask: task) else {return}
        let taskId = task.taskId
        let progressInfo = BDPlugin.propertyLock.withLock({
            return BDPlugin.progressInfo[taskId]
        })
        if progressInfo == nil {
            NativeRetry.consumeFallbackIfNeeded(task: task)
            NativeScheduled.consumeFallbackIfNeeded(task: task)
            // first call to this method: send 'running' status update
            processStatusUpdate(task: task, status: TaskStatus.running)
            processProgressUpdate(task: task, progress: 0.0)
            BDPlugin.propertyLock.withLock({
                BDPlugin.progressInfo[task.taskId] = (lastProgressUpdateTime: 0, lastProgressValue: 0.0, lastTotalBytesDone: 0, lastNetworkSpeed: -1.0)
            })
            // notify if needed
            let notificationConfig = getNotificationConfigFrom(urlSessionTask: urlSessionTask)
            if (notificationConfig != nil) {
                updateNotification(task: task, notificationType: .running, notificationConfig: notificationConfig)
            }
        }
        updateProgress(task: task, totalBytesExpected: totalBytesExpectedToSend, totalBytesDone: totalBytesSent)
    }
    
    /// Process end of downloadTask sent by the urlSession.
    ///
    /// If successful, (over)write file to final destination per Task info
    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        guard var task = getTaskFrom(urlSessionTask: downloadTask),
              let response = downloadTask.response as? HTTPURLResponse
        else {
            os_log("Could not find task associated urlSessionTask %d, or did not get HttpResponse", log: log,  type: .info, downloadTask.taskIdentifier)
            return}
        NativeRetry.consumeFallbackIfNeeded(task: task)
        NativeScheduled.consumeFallbackIfNeeded(task: task)
        let responseHeaders = response.allHeaderFields
        let taskId = task.taskId
        var (mimeType, charSet) = BDPlugin.propertyLock.withLock({
            let mimeType = BDPlugin.mimeTypes.removeValue(forKey: taskId)
            let charSet = BDPlugin.charSets.removeValue(forKey: taskId)
            BDPlugin.tasksWithModifications.removeValue(forKey: taskId)
            BDPlugin.tasksWithContentLengthOverride.removeValue(forKey: taskId)
            BDPlugin.initialResponseDataProcessed.remove(taskId)
            return (mimeType, charSet)
        })
        if mimeType == nil && charSet == nil {
            extractContentType(responseHeaders: responseHeaders, task: task)
            (mimeType, charSet) = BDPlugin.propertyLock.withLock({
                (BDPlugin.mimeTypes.removeValue(forKey: taskId), BDPlugin.charSets.removeValue(forKey: taskId))
            })
        }
        let notificationConfig = getNotificationConfigFrom(urlSessionTask: downloadTask)
        if response.statusCode == 404 {
            let responseBody = readFile(url: location, maxBytes: UrlSessionDelegate.maxErrorBodyBytes)
            processStatusUpdate(task: task, status: TaskStatus.notFound, responseBody: responseBody, responseHeaders: responseHeaders, responseStatusCode: response.statusCode)
            updateNotification(task: task, notificationType: .error, notificationConfig: notificationConfig)
            return
        }
        if !(200...206).contains(response.statusCode)   {
            os_log("TaskId %@ returned response code %d", log: log,  type: .info, task.taskId, response.statusCode)
            let responseBody = readFile(url: location, maxBytes: UrlSessionDelegate.maxErrorBodyBytes)
            processStatusUpdate(task: task, status: TaskStatus.failed, taskException: TaskException(type: .httpResponse, httpResponseCode: response.statusCode, description: responseBody?.isEmpty == false ? responseBody! : HTTPURLResponse.localizedString(forStatusCode: response.statusCode)))
            if task.retriesRemaining == 0 {
                // update notification only if no retries remaining
                updateNotification(task: task, notificationType: .error, notificationConfig: notificationConfig)
            }
            return
        }
        do {
            var finalStatus = TaskStatus.failed
            var taskException: TaskException? = nil
            var responseBody: String? = nil
            defer {
                processStatusUpdate(task: task,
                                    status: finalStatus,
                                    taskException: taskException,
                                    responseBody: responseBody,
                                    responseHeaders: responseHeaders,
                                    responseStatusCode: response.statusCode,
                                    mimeType: mimeType,
                                    charSet: charSet)
                if finalStatus != TaskStatus.failed || task.retriesRemaining == 0 {
                    // update notification only if not failed, or no retries remaining
                    updateNotification(task: task, notificationType: notificationTypeForTaskStatus(status: finalStatus), notificationConfig: notificationConfig)
                }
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
    )
    {
        guard let task = getTaskFrom(urlSessionTask: dataTask)
        else {
            os_log("Could not find task associated urlSessionTask %d", log: log,  type: .info, dataTask.taskIdentifier)
            return
        }
        BDPlugin.propertyLock.withLock({
            var dataList = BDPlugin.responseBodyData[task.taskId] ?? []
            let currentSize = dataList.reduce(0) { $0 + $1.count }
            let remaining = UrlSessionDelegate.maxResponseBodyBytes - currentSize
            if remaining > 0 {
                if data.count <= remaining {
                    dataList.append(data)
                } else {
                    dataList.append(data.prefix(remaining))
                }
                BDPlugin.responseBodyData[task.taskId] = dataList
            }
        })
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
    
    /// Get response body for upload task with this [taskId]
    private func getResponseBody(taskId: String) -> String? {
        guard let dataList = BDPlugin.propertyLock.withLock( { BDPlugin.responseBodyData[taskId] }),
              !dataList.isEmpty else {
            return nil
        }
        var allData = Data()
        dataList.forEach { data in
            allData.append(data)
        }
        return String(decoding: allData, as: UTF8.self)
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
        let suppressedIds = BDPlugin.propertyLock.withLock { BDPlugin.suppressedUrlSessionTaskIdentifiers }
        return urlSessionTasks
            .filter { $0.state != .canceling && !suppressedIds.contains($0.taskIdentifier) }
            .compactMap({ getTaskFrom(urlSessionTask: $0) })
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
