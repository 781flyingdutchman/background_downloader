//
//  TaskFunctions.swift
//  background_downloader
//
//  Created on 2/11/23.
//

import Foundation
import Flutter
import os.log

let updatesQueue = DispatchQueue(label: "updatesProcessingQueue")
let separatorString = "***<<<|>>>***"

/// True if this task expects to provide progress updates
func providesProgressUpdates(task: Task) -> Bool {
    return task.updates == Updates.progressUpdates.rawValue || task.updates == Updates.statusChangeAndProgressUpdates.rawValue
}

/// True if this task expects to provide status updates
func providesStatusUpdates(downloadTask: Task) -> Bool {
    return downloadTask.updates == Updates.statusChange.rawValue || downloadTask.updates == Updates.statusChangeAndProgressUpdates.rawValue
}

/// True if this task is a DownloadTask, UriDownloadTask or ParallelDownloadTask
func isDownloadTask(task: Task) -> Bool {
    return task.taskType == "DownloadTask" || task.taskType == "UriDownloadTask" || task.taskType == "ParallelDownloadTask"
}

/// True if this task is a ParallelDownloadTask, false if not
func isParallelDownloadTask(task: Task) -> Bool
{
    return task.taskType == "ParallelDownloadTask"
}

/// True if this task is an UploadTask, false if not
///
/// A MultiUploadTask is also an UploadTask
func isUploadTask(task: Task) -> Bool {
    return task.taskType == "UploadTask" || task.taskType == "UriUploadTask" || task.taskType == "MultiUploadTask"
}

/// True if this task is a MultiUploadTask, false if not
func isMultiUploadTask(task: Task) -> Bool {
    return task.taskType == "MultiUploadTask"
}

/// True if this task is a binary UploadTask
func isBinaryUploadTask(task: Task) -> Bool {
    return isUploadTask(task: task) && task.post?.lowercased() == "binary"
}

/// True if this task is a UriDownloadTask or UriUploadTask
func isUriTask(task: Task) -> Bool {
    return task.taskType == "UriDownloadTask" || task.taskType == "UriUploadTask"
}

/// True if this is a DataTask
func isDataTask(task: Task) -> Bool {
    return task.taskType == "DataTask"
}

/// True if this is a LogicalTask
func isLogicalTask(task: Task) -> Bool {
    return task.taskType == "LogicalTask"
}

/// Returns the parent LogicalTask's taskId if [task] is a logical sub-task, otherwise nil
func logicalParentId(task: Task) -> String? {
    return task.options?.subTaskOptions?.parentTaskId
}

/// True if this state is not a final state (i.e. more changes may happen)
func isNotFinalState(status: TaskStatus) -> Bool {
    return status == .enqueued || status == .running || status == .waitingToRetry || status == .paused
}

/// True if this state is a final state (i.e. no more changes will happen)
func isFinalState(status: TaskStatus) -> Bool {
    return !isNotFinalState(status: status)
}

/// Returns the absolute path to the file represented by this task
/// based on the [Task.filename] (default) or [withFilename]
///
/// If the task is a MultiUploadTask and no [withFilename] is given,
/// returns the empty string, as there is no single path that can be
/// returned
func getFilePath(for task: Task, withFilename: String? = nil) -> String? {
    if isMultiUploadTask(task: task) && withFilename == nil {
        return ""
    }
    let rawFilename = withFilename ?? task.filename
    let safeFilename: String
    if rawFilename == "?" {
        safeFilename = rawFilename
    } else {
        let sanitized = sanitizeFilename(rawFilename)
        guard !sanitized.isEmpty else {
            os_log("Rejected invalid filename: %@", log: log, type: .error, rawFilename)
            return nil
        }
        safeFilename = sanitized
    }
    guard let directory = try? directoryForTask(task: task)
    else {
        return nil
    }
    let fileUrl = directory.appendingPath(safeFilename)
    if task.baseDirectory != BaseDirectory.root.rawValue {
        guard isFileURL(fileUrl, within: directory) else {
            os_log("Rejected filePath escaping task directory: %@", log: log, type: .error, fileUrl.path)
            return nil
        }
    }
    return fileUrl.path
}

private let controlCharsRegEx = try! NSRegularExpression(pattern: #"[\u0000-\u001F\u007F]"#)
private let illegalFilenameCharsRegEx = try! NSRegularExpression(pattern: #"[:<>"|?*]"#)
private let trailingDotsAndSpacesRegEx = try! NSRegularExpression(pattern: #"[. ]+$"#)
private let onlyUnderscoresOrDotsRegEx = try! NSRegularExpression(pattern: #"^[_.]+$"#)
private let windowsReservedNameRegEx = try! NSRegularExpression(
    pattern: #"^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$"#,
    options: .caseInsensitive
)

/// Strips ASCII control characters (`0x00`–`0x1F`, `0x7F`), including `\r` and `\n`,
/// to prevent HTTP / multipart header injection.
func sanitizeHeaderValue(_ value: String) -> String {
    return controlCharsRegEx.stringByReplacingMatches(
        in: value,
        options: [],
        range: NSRange(value.startIndex..<value.endIndex, in: value),
        withTemplate: ""
    ).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Sanitizes an untrusted `rawFilename` into a safe single-segment filename.
func sanitizeFilename(_ rawFilename: String) -> String {
    if rawFilename == "?" {
        return ""
    }
    var s = rawFilename.replacingOccurrences(of: "\\", with: "/")
    if let lastSlash = s.lastIndex(of: "/") {
        s = String(s[s.index(after: lastSlash)...])
    }
    s = controlCharsRegEx.stringByReplacingMatches(
        in: s,
        options: [],
        range: NSRange(s.startIndex..<s.endIndex, in: s),
        withTemplate: ""
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    s = illegalFilenameCharsRegEx.stringByReplacingMatches(
        in: s,
        options: [],
        range: NSRange(s.startIndex..<s.endIndex, in: s),
        withTemplate: "_"
    )
    s = trailingDotsAndSpacesRegEx.stringByReplacingMatches(
        in: s,
        options: [],
        range: NSRange(s.startIndex..<s.endIndex, in: s),
        withTemplate: ""
    )
    if s.isEmpty || s == "." || s == ".." {
        return ""
    }
    let fullRange = NSRange(s.startIndex..<s.endIndex, in: s)
    if onlyUnderscoresOrDotsRegEx.firstMatch(in: s, options: [], range: fullRange) != nil ||
        windowsReservedNameRegEx.firstMatch(in: s, options: [], range: fullRange) != nil {
        return ""
    }
    return s
}

/// Resolves symlinks on the deepest existing ancestor of `url` and re-appends remaining
/// standardized components so `/var` -> `/private/var` matches before file creation.
func canonicalPath(for url: URL) -> String {
    let standardized = url.standardizedFileURL
    var current = standardized
    var tailComponents: [String] = []
    let fm = FileManager.default
    while true {
        if fm.fileExists(atPath: current.path) {
            var resolved = current.resolvingSymlinksInPath()
            for component in tailComponents.reversed() {
                resolved = resolved.appendingPathComponent(component)
            }
            return resolved.standardizedFileURL.path
        }
        let parent = current.deletingLastPathComponent()
        if parent.path == current.path {
            return standardized.path
        }
        tailComponents.append(current.lastPathComponent)
        current = parent
    }
}

/// Returns `true` if `fileURL` resolves strictly inside `directoryURL`.
func isFileURL(_ fileURL: URL, within directoryURL: URL) -> Bool {
    let base = canonicalPath(for: directoryURL)
    let target = canonicalPath(for: fileURL)
    let prefix = base.hasSuffix("/") ? base : base + "/"
    return target.hasPrefix(prefix)
}

/// Returns `true` if `dirURL` resolves to `baseURL` or a subdirectory strictly inside it.
func isDirectoryURL(_ dirURL: URL, withinOrEqual baseURL: URL) -> Bool {
    let base = canonicalPath(for: baseURL)
    let target = canonicalPath(for: dirURL)
    let prefix = base.hasSuffix("/") ? base : base + "/"
    return target == base || target.hasPrefix(prefix)
}

func stripFileExtension ( _ filename: String ) -> String {
    var components = filename.components(separatedBy: ".")
    guard components.count > 1 else { return filename }
    components.removeLast()
    return components.joined(separator: ".")
}

/// Suggests a filename based on response headers and a URL.
/// If none can be derived, returns an empty string.
///
/// - Parameters:
///   - responseHeaders: The response headers dictionary.
///   - urlString: The URL string the file would be downloaded from.
/// - Returns: A suggested filename, derived from the headers or the URL.
func suggestFilename(responseHeaders: [AnyHashable: Any], urlString: String) -> String {
    do {
        if let disposition = responseHeaders["Content-Disposition"] as? String ?? responseHeaders["content-disposition"] as? String {
            // Try filename*=UTF-8'language'"encodedFilename"
            let encodedFilenameRegEx = try NSRegularExpression(pattern: #"filename\*=\s*([^']+)'([^']*)'(?:"([^"]+)"|([^;]+))"#, options: .caseInsensitive)
            let range = NSRange(location: 0, length: disposition.utf16.count)
            if let match = encodedFilenameRegEx.firstMatch(in: disposition, options: [], range: range),
               let encodingRange = Range(match.range(at: 1), in: disposition) {
                let valueNSRange = match.range(at: 3).location != NSNotFound ? match.range(at: 3) : match.range(at: 4)
                if let filenameRange = Range(valueNSRange, in: disposition) {
                    let encoding = String(disposition[encodingRange]).uppercased()
                    let rawFilename = String(disposition[filenameRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if encoding == "UTF-8" {
                        if let decodedFilename = rawFilename.removingPercentEncoding {
                            let sanitized = sanitizeFilename(decodedFilename)
                            if !sanitized.isEmpty {
                                return sanitized
                            }
                        } else {
                            os_log("Could not interpret suggested filename (UTF-8 url encoded) %@", log: log, type: .debug, rawFilename)
                        }
                    } else {
                        let sanitized = sanitizeFilename(rawFilename)
                        if !sanitized.isEmpty {
                            return sanitized
                        }
                    }
                }
            }

            // Try filename="filename" or filename=filename
            let plainFilenameRegEx = try NSRegularExpression(pattern: #"filename=\s*(?:"([^"]+)"|([^;]+))"#, options: .caseInsensitive)
            if let match = plainFilenameRegEx.firstMatch(in: disposition, options: [], range: range) {
                let valueNSRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
                if let filenameRange = Range(valueNSRange, in: disposition) {
                    let sanitized = sanitizeFilename(String(disposition[filenameRange]))
                    if !sanitized.isEmpty {
                        return sanitized
                    }
                }
            }
        }
    } catch {
        os_log("Error parsing suggested filename from headers: %@", log: log, type: .error, error.localizedDescription)
    }

    os_log("Could not determine suggested filename from server", log: log, type: .debug)

    // Try filename derived from last path segment of the url
    if let url = URL(string: urlString), !url.lastPathComponent.isEmpty {
        let sanitized = sanitizeFilename(url.lastPathComponent)
        if !sanitized.isEmpty {
            return sanitized
        }
    }

    os_log("Could not parse URL pathSegment for suggested filename", log: log, type: .debug)
    return "" // Default fallback
}

/**
 * Returns a copy of the task with the [Task.filename] property changed
 * to the filename suggested by the server, or derived from the url, or
 * unchanged.
 *
 * If [unique] is true, the filename is guaranteed not to already exist. This
 * is accomplished by adding a suffix to the suggested filename with a number,
 * e.g. "data (2).txt"
 *
 * The server-suggested filename is obtained from the  [responseHeaders] entry
 * "Content-Disposition"
 */
func taskWithSuggestedFilenameFromResponseHeaders(
    task: Task,
    responseHeaders: [AnyHashable: Any],
    unique: Bool = false
) -> Task {
    let suggestedFilenameValue = suggestFilename(responseHeaders: responseHeaders, urlString: task.url)
    
    if !suggestedFilenameValue.isEmpty {
        return uniqueFilename(task: task.copyWith(filename: suggestedFilenameValue), unique: unique)
    }
    if task.filename == "?" {
        let fallback = String(UInt32.random(in: 1...UInt32.max))
        return uniqueFilename(task: task.copyWith(filename: fallback), unique: unique)
    }
    
    // If everything fails, return the task with an unchanged filename
    // except for possibly making it unique
    return uniqueFilename(task: task, unique: unique)
}

/// Returns [Task] with a filename similar to the one
/// supplied, but unused.
///
/// If [unique], filename will sequence up in "filename (8).txt" format,
/// otherwise returns the [task]
func uniqueFilename(task: Task, unique: Bool) -> Task {
    if !unique {
        return task
    }
    let sequenceRegEx = try! NSRegularExpression(pattern: #"\((\d+)\)\.?[^.]*$"#)
    let extensionRegEx = try! NSRegularExpression(pattern: #"\.[^.]*$"#)
    var newTask = task
    guard let filePath = getFilePath(for: task) else {
        return task
    }
    var exists = FileManager.default.fileExists(atPath: filePath)
    while exists {
        let range = NSMakeRange(0, newTask.filename.utf16.count)
        let extMatch = extensionRegEx.firstMatch(in: newTask.filename, options: [], range: range)
        let extString: String
        if let extMatch = extMatch, let swiftExtRange = Range(extMatch.range, in: newTask.filename) {
            extString = String(newTask.filename[swiftExtRange])
        } else {
            extString = ""
        }
        let seqMatch = sequenceRegEx.firstMatch(in: newTask.filename, options: [], range: range)
        let seqString: String
        if let seqMatch = seqMatch, let swiftSeqGroupRange = Range(seqMatch.range(at: 1), in: newTask.filename) {
            seqString = String(newTask.filename[swiftSeqGroupRange])
        } else {
            seqString = ""
        }
        let newSequence = (Int(seqString) ?? 0) + 1
        let newFilename: String
        if let seqMatch = seqMatch, let swiftSeqRange = Range(seqMatch.range, in: newTask.filename) {
            newFilename = "\(newTask.filename[..<swiftSeqRange.lowerBound])(\(newSequence))\(extString)"
        } else {
            let baseNameWithoutExtension = stripFileExtension(newTask.filename)
            newFilename = "\(baseNameWithoutExtension) (\(newSequence))\(extString)"
        }
        newTask = newTask.copyWith(filename: newFilename)
        guard let filePath = getFilePath(for: newTask) else {
            return task
        }
        exists = FileManager.default.fileExists(atPath: filePath)
    }
    return newTask
}

/**
 * Parses the range in a Range header, and returns a Pair representing
 * the range. The format needs to be "bytes=10-20"
 *
 * A missing lower range is substituted with 0L, and a missing upper
 * range with null.  If the string cannot be parsed, returns (0L, null)
 */
func parseRange(rangeStr: String) -> (Int64, Int64?) {
    let regex = try! NSRegularExpression(pattern: #"bytes=(\d*)-(\d*)"#)
    let range = NSRange(location: 0, length: rangeStr.utf16.count)
    guard let match = regex.firstMatch(in: rangeStr, options: [], range: range) else {
        return (0, nil)
    }
    let start: Int64 = if let startRange = Range(match.range(at: 1), in: rangeStr), !startRange.isEmpty {
        Int64(rangeStr[startRange]) ?? 0
    } else {
        0
    }
    let end: Int64? = if let endRange = Range(match.range(at: 2), in: rangeStr), !endRange.isEmpty {
        Int64(rangeStr[endRange])
    } else {
        nil
    }
    return (start, end)
}

/// Returns the content length extracted from the [responseHeaders], or from
/// the [task] headers
func getContentLength(responseHeaders: [AnyHashable: Any], task: Task) -> Int64 {
    // On iOS, the header has already been parsed for Content-Length so we don't need to
    // repeat that here (actually, we use the bytesExpectedToSend which is for some reason
    // not always set even whe a Content-Length is set)
    // Try extracting content length from Range header
    let taskRangeHeader = task.headers["Range"] ?? ""
    let taskRange = parseRange(rangeStr: taskRangeHeader)
    if let end = taskRange.1 {
        let rangeLength = end - taskRange.0 + 1
        os_log("TaskId %@ contentLength set to %d based on Range header", log: log, type: .info, task.taskId, rangeLength)
        return rangeLength
    }
    
    // try extracting it from a special "Known-Content-Length" header
    let knownLength = Int64(task.headers["Known-Content-Length"] ?? "-1") ?? -1
    if knownLength != -1 {
        os_log("TaskId %@ contentLength set to %d based on Known-Content-Length header", log: log, type: .info, task.taskId, knownLength)
    } else {
        os_log("TaskId %@ contentLength undetermined", log: log, type: .info, task.taskId)
    }
    return knownLength
}

/// Sets the mimeType and charSet extracted from the Content-Type header
/// in [responseHeaders] and stores in static maps keyed by [task.taskId]
func extractContentType(responseHeaders: [AnyHashable: Any], task: Task)  {
    guard let contentType = responseHeaders.first(where: {
        ($0.key as? String)?.lowercased() == "content-type"
    })?.value as? String else { return }
    let regEx = try! NSRegularExpression(pattern: #"(.*);\s*charset\s*=(.*)"#)
    let range = NSMakeRange(0, contentType.utf16.count)
    let match = regEx.firstMatch(in: contentType, options: [], range: range)
    BDPlugin.propertyLock.withLock({
        if let match = match {
            let mimeType = String(contentType[Range(match.range(at: 1), in: contentType)!])
            let charSet = String(contentType[Range(match.range(at: 2), in: contentType)!])
            BDPlugin.mimeTypes[task.taskId] = mimeType
            BDPlugin.charSets[task.taskId] = charSet
        } else {
            BDPlugin.mimeTypes[task.taskId] = contentType
        }
    })
}



/// Returns a list of fileData elements, one for each file to upload.
/// Each element is a triple containing fileField, full filePath, mimeType
///
/// The lists are stored in the similarly named String fields as a JSON list,
/// with each list the same length. For the filenames list, if a filename refers
/// to a file that exists (i.e. it is a full path) then that is the filePath used,
/// otherwise the filename is appended to the [Task.baseDirectory] and [Task.directory]
/// to form a full file path
func extractFilesData(task: Task) -> [((String, String, String))] {
    let decoder = JSONDecoder()
    guard
        let fileFieldStr = task.fileField,
        let mimeTypeStr = task.mimeType,
        let fileFieldsData = fileFieldStr.data(using: .utf8),
        let filenamesData = task.filename.data(using: .utf8),
        let mimeTypesData = mimeTypeStr.data(using: .utf8),
        let fileFields = try? decoder.decode([String].self, from: fileFieldsData),
        let filenames = try? decoder.decode([String].self, from: filenamesData),
        let mimeTypes = try? decoder.decode([String].self, from: mimeTypesData),
        fileFields.count == filenames.count,
        fileFields.count == mimeTypes.count
    else {
        os_log("Could not parse filesData for taskId %@", log: log, type: .error, task.taskId)
        return []
    }
    var result = [(String, String, String)]()
    for i in 0 ..< fileFields.count {
        let fileUrl = URL(string: filenames[i])
        let decodedFileUrl = fileUrl != nil ? decodeToFileUrl(uri: fileUrl!) : nil
        if decodedFileUrl?.scheme == "file", let decodedPath = decodedFileUrl?.path {
            // URI mode, return path
            result.append((fileFields[i], decodedPath, mimeTypes[i]))
        } else {
            // Only treat explicit absolute paths as full paths; relative names always resolve
            // against baseDirectory and directory (never process CWD).
            if filenames[i].hasPrefix("/") && FileManager.default.fileExists(atPath: filenames[i]) {
                result.append((fileFields[i], filenames[i], mimeTypes[i]))
            } else {
                result.append((
                    fileFields[i],
                    getFilePath(for: task, withFilename: filenames[i]) ?? "",
                    mimeTypes[i]
                ))
            }
        }
    }
    return result
}

/// Return the host name for the task's url or ""
func getHost(_ task: Task) -> String  {
    return URL(string: task.url)?.host ?? ""
}
    
/// Calculate progress, network speed and time remaining, and send this at an appropriate
/// interval to the Dart side
func updateProgress(task: Task, totalBytesExpected: Int64, totalBytesDone: Int64) {
    let info = BDPlugin.propertyLock.withLock({
        return BDPlugin.progressInfo[task.taskId] ?? (lastProgressUpdateTime: 0.0, lastProgressValue: 0.0, lastTotalBytesDone: 0, lastNetworkSpeed: -1.0)
    })
    let now = Date().timeIntervalSince1970
    if totalBytesExpected > 0 && now > info.lastProgressUpdateTime + 0.5 {
        let progress = min(Double(totalBytesDone) / Double(totalBytesExpected), 0.999)
        if (progress - info.lastProgressValue > 0.02) || (progress > info.lastProgressValue && now > info.lastProgressUpdateTime + 2.5) {
            // calculate network speed and time remaining
            let now = Date().timeIntervalSince1970
            let timeSinceLastUpdate = now - info.lastProgressUpdateTime
            let bytesSinceLastUpdate = totalBytesDone - info.lastTotalBytesDone
            let currentNetworkSpeed: Double = (timeSinceLastUpdate > 3600 || timeSinceLastUpdate <= 0 || bytesSinceLastUpdate < 0)
                ? -1.0
                : Double(bytesSinceLastUpdate) / timeSinceLastUpdate / 1000000.0
            let newNetworkSpeed = currentNetworkSpeed == -1.0
                ? -1.0
                : (info.lastNetworkSpeed == -1.0 ? currentNetworkSpeed : (info.lastNetworkSpeed * 3.0 + currentNetworkSpeed) / 4.0)
            let remainingBytes = (1.0 - progress) * Double(totalBytesExpected)
            let timeRemaining: TimeInterval = newNetworkSpeed > 0 && newNetworkSpeed.isFinite && remainingBytes >= 0
                ? (remainingBytes / newNetworkSpeed / 1000000.0)
                : -1.0
            BDPlugin.propertyLock.withLock({
                BDPlugin.progressInfo[task.taskId] = (lastProgressUpdateTime: now, lastProgressValue: progress, lastTotalBytesDone: totalBytesDone, lastNetworkSpeed: newNetworkSpeed)
            })
            processProgressUpdate(task: task, progress: progress, expectedFileSize: totalBytesExpected, networkSpeed: newNetworkSpeed, timeRemaining: timeRemaining)
        }
    }
}


/// Processes a change in status for the task
///
/// Sends status update via the background channel to Dart, if requested
/// If the task is finished, processes a final progressUpdate update and removes
/// task from persistent storage
func processStatusUpdate(
    task: Task,
    status: TaskStatus,
    taskException: TaskException? = nil,
    responseBody: String? = nil,
    responseHeaders: [AnyHashable:Any]? = nil,
    responseStatusCode: Int? = nil,
    mimeType: String? = nil,
    charSet: String? = nil,
    retryResumeDataBase64: String = "",
    suppressRetry: Bool = false
) {
    // Intercept status updates resulting from re-enqueue requests, which
    // themselves are triggered by a change in WiFi requirement
    let interceptedResult: (intercepted: Bool, reEnqueue: Bool, isBatchEmpty: Bool, notificationConfig: String?) = BDPlugin.propertyLock.withLock {
        if BDPlugin.tasksToReEnqueue.remove(task) != nil {
            let isBatchEmpty = BDPlugin.tasksToReEnqueue.isEmpty
            if [TaskStatus.paused, TaskStatus.canceled, TaskStatus.failed].contains(status) {
                _ = BDPlugin.progressInfo.removeValue(forKey: task.taskId) // ensure .running update on re-enqueue
                BDPlugin.initialResponseDataProcessed.remove(task.taskId)
                let notifConfig = BDPlugin.notificationConfigJsonStrings[task.taskId]
                return (true, true, isBatchEmpty, notifConfig)
            }
            return (true, false, isBatchEmpty, nil)
        }
        return (false, false, false, nil)
    }
    if interceptedResult.intercepted {
        if interceptedResult.reEnqueue {
            let resumeDataAsBase64String: String
            if status == .paused {
                resumeDataAsBase64String = NativeStore.shared.getResumeData(taskId: task.taskId)?.data ?? ""
            } else {
                NativeStore.shared.deleteResumeData(taskId: task.taskId)
                resumeDataAsBase64String = ""
            }
            let reEnqueueData = EnqueueItem(
                task: task,
                notificationConfigJsonString: interceptedResult.notificationConfig,
                resumeDataAsBase64String: resumeDataAsBase64String
            )
            WiFiQueue.shared.reEnqueue(reEnqueueData)
        }
        if interceptedResult.isBatchEmpty {
            WiFiQueue.shared.reEnqueue(nil) // signal end of batch
        }
        if interceptedResult.reEnqueue {
            if BDPlugin.currentHoldingQueue() != nil && providesStatusUpdates(downloadTask: task) {
                let enqueuedUpdate = TaskStatusUpdate(task: task, taskStatus: .enqueued)
                let storeStatusLocally = {
                    guard let jsonData = try? JSONEncoder().encode(enqueuedUpdate) else {
                        return
                    }
                    storeLocally(namespace: .statusUpdates, taskId: task.taskId, item: jsonData)
                }
                if !postOnBackgroundChannel(method: "statusUpdate", task: task, arg: enqueuedUpdate.argList(), onMainThreadFailure: storeStatusLocally) {
                    storeStatusLocally()
                }
            }
            return
        }
        return
    }

    if logicalParentId(task: task) != nil {
        if isFinalState(status: status) {
            BDPlugin.propertyLock.withLock {
                BDPlugin.progressInfo.removeValue(forKey: task.taskId)
                BDPlugin.remainingBytesToDownload.removeValue(forKey: task.taskId)
                BDPlugin.tasksWithModifications.removeValue(forKey: task.taskId)
                BDPlugin.tasksWithContentLengthOverride.removeValue(forKey: task.taskId)
                BDPlugin.responseBodyData.removeValue(forKey: task.taskId)
                BDPlugin.notificationConfigJsonStrings.removeValue(forKey: task.taskId)
                BDPlugin.taskIdsThatCanResume.remove(task.taskId)
                BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.remove(task.taskId)
                BDPlugin.initialResponseDataProcessed.remove(task.taskId)
            }
            // Keep resumeData when a failed sub-task still has retries remaining
            // so LogicalTaskManager.onSubTaskStatusUpdate can consume it on auto-retry.
            if status != .failed || task.retriesRemaining == 0 {
                NativeStore.shared.deleteResumeData(taskId: task.taskId)
            }
        }
        LogicalTaskManager.shared.onSubTaskStatusUpdate(
            subTask: task,
            status: status,
            taskException: taskException,
            responseBody: responseBody,
            responseStatusCode: responseStatusCode,
            responseHeaders: responseHeaders,
            mimeType: mimeType,
            charSet: charSet
        )
        return
    }

    // Normal status update

    let retryNeeded: Bool = {
        guard status == TaskStatus.failed && !suppressRetry else { return false }
        if task.options?.retryConfig != nil {
            let resumeBytes = NativeRetry.extractResumeBytes(from: Data(base64Encoded: retryResumeDataBase64)) ?? 0
            return NativeRetry.willRetryAfterFailure(task: task, durableBytes: resumeBytes)
        }
        return task.retriesRemaining > 0
    }()
    if retryNeeded {
        let effectiveNotifConfig = BDPlugin.propertyLock.withLock {
            let notif = BDPlugin.notificationConfigJsonStrings.removeValue(forKey: task.taskId)
            BDPlugin.progressInfo.removeValue(forKey: task.taskId)
            BDPlugin.remainingBytesToDownload.removeValue(forKey: task.taskId)
            BDPlugin.tasksWithModifications.removeValue(forKey: task.taskId)
            BDPlugin.tasksWithContentLengthOverride.removeValue(forKey: task.taskId)
            BDPlugin.responseBodyData.removeValue(forKey: task.taskId)
            BDPlugin.taskIdsThatCanResume.remove(task.taskId)
            BDPlugin.taskCanResumeById.removeValue(forKey: task.taskId)
            BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.remove(task.taskId)
            return notif
        }
        let localResume = NativeStore.shared.popResumeData(taskId: task.taskId)?.data ?? ""
        let fallbackResume = !retryResumeDataBase64.isEmpty ? retryResumeDataBase64 : localResume
        NativeRetry.scheduleRetry(
            task: task,
            notificationConfigJsonString: effectiveNotifConfig,
            resumeDataAsBase64String: fallbackResume
        )
        return
    }
    // if task is in final state, process a final progressUpdate
    if isFinalState(status: status) {
        NativeRetry.clearRetryState(taskId: task.taskId)
    }
    switch (status) {
        case .complete:
            processProgressUpdate(task: task, progress: 1.0)
        case .failed:
            processProgressUpdate(task: task, progress: -1.0)
        case .canceled:
            processProgressUpdate(task: task, progress: -2.0)
        case .notFound:
            processProgressUpdate(task: task, progress: -3.0)
        case .paused:
            processProgressUpdate(task: task, progress: -5.0)
        default:
            break
    }
    if status == .paused && logicalParentId(task: task) == nil {
        if task.group != chunkGroup {
            NativeStore.shared.putPausedTask(task)
        }
        let resolvedCanResume: Bool
        if isLogicalTask(task: task) {
            let logicalCanResume = BDPlugin.getTaskCanResume(taskId: task.taskId) ?? task.allowPause
            if logicalCanResume {
                NativeStore.shared.putResumeData(ResumeData(task: task, data: ""))
            }
            resolvedCanResume = logicalCanResume
        } else {
            resolvedCanResume = NativeStore.shared.hasResumeData(taskId: task.taskId)
        }
        if resolvedCanResume {
            BDPlugin.clearTaskCanResume(taskId: task.taskId, completeWaitersWith: true)
        } else {
            BDPlugin.setTaskCanResume(taskId: task.taskId, canResume: false)
        }
    }
    if isFinalState(status: status) && logicalParentId(task: task) == nil {
        NativeStore.shared.deletePausedTask(taskId: task.taskId)
        if status != .failed {
            NativeStore.shared.deleteResumeData(taskId: task.taskId)
        }
        let finalCanResume = status == .failed
            ? NativeStore.shared.hasResumeData(taskId: task.taskId)
            : false
        if finalCanResume {
            BDPlugin.clearTaskCanResume(taskId: task.taskId, completeWaitersWith: true)
        } else {
            BDPlugin.setTaskCanResume(taskId: task.taskId, canResume: false)
        }
    }
    // determine the TaskStatusUpdate
    let finalResponseStatusCode = status == .complete || status == .notFound
        ? responseStatusCode
        : nil
    let finalTaskException = taskException == nil
        ? TaskException(type: .general, httpResponseCode: -1, description: "")
        : taskException
    let statusUpdate = isFinalState(status: status)
        ? TaskStatusUpdate(task: task,
                           taskStatus: status,
                           exception: status == .failed ? finalTaskException : nil,
                           responseBody: responseBody,
                           responseStatusCode: (status == .complete || status == .notFound) ? finalResponseStatusCode : nil,
                           responseHeaders: lowerCasedStringStringMap(responseHeaders),
                           mimeType: mimeType,
                           charSet: charSet)
        : TaskStatusUpdate(task: task, taskStatus: status)
    if let onNativeTaskStatusChange = BDPlugin.onNativeTaskStatusChange {
        onNativeTaskStatusChange(task, statusUpdate)
    }
    if providesStatusUpdates(downloadTask: task) {
        let arg = statusUpdate.argList()
        let storeStatusLocally = {
            // store update locally as a merged task/status JSON string, without error info
            guard let jsonData = try? JSONEncoder().encode(statusUpdate) else {
                os_log("Could not store status update locally", log: log, type: .debug)
                return
            }
            storeLocally(namespace: .statusUpdates, taskId: task.taskId, item: jsonData)
        }
        if !postOnBackgroundChannel(method: "statusUpdate", task: task, arg: arg, onMainThreadFailure: storeStatusLocally) {
            storeStatusLocally()
        }
    }
    if isFinalState(status: status) {
        // remove references to this task that are no longer needed
        BDPlugin.propertyLock.withLock {
            BDPlugin.progressInfo.removeValue(forKey: task.taskId)
            BDPlugin.remainingBytesToDownload.removeValue(forKey: task.taskId)
            BDPlugin.tasksWithModifications.removeValue(forKey: task.taskId)
            BDPlugin.tasksWithContentLengthOverride.removeValue(forKey: task.taskId)
            BDPlugin.responseBodyData.removeValue(forKey: task.taskId)
            BDPlugin.notificationConfigJsonStrings.removeValue(forKey: task.taskId)
            BDPlugin.taskIdsThatCanResume.remove(task.taskId)
            BDPlugin.taskIdsProgrammaticallyCanceledAfterStart.remove(task.taskId)
        }
        if task.options?.hasOnFinishedCallback() == true {
            UrlSessionDelegate.enterPendingBackgroundCallback()
            _Concurrency.Task {
                defer { UrlSessionDelegate.leavePendingBackgroundCallback() }
                if !(await invokeOnTaskFinishedCallback(taskStatusUpdate: statusUpdate)) {
                    os_log("Could not invoke onTaskFinishedCallback", log: log, type: .error)
                }
            }
        }
        NativeDependent.onTaskFinalStatus(taskId: task.taskId, status: status)
    }
}


/// Processes a progress update for the task
///
/// Sends progress update via the background channel to Dart, if requested
func processProgressUpdate(task: Task, progress: Double, expectedFileSize: Int64 = -1, networkSpeed: Double = -1.0, timeRemaining: TimeInterval = -1.0) {
    if logicalParentId(task: task) != nil {
        LogicalTaskManager.shared.onSubTaskProgressUpdate(
            subTask: task,
            progress: progress,
            expectedFileSize: expectedFileSize,
            networkSpeed: networkSpeed,
            timeRemaining: timeRemaining
        )
        return
    }
    if let onNativeTaskProgressChange = BDPlugin.onNativeTaskProgressChange {
        onNativeTaskProgressChange(task, progress)
    }
    if providesProgressUpdates(task: task) {
        let millis = timeRemaining * 1000.0
        // Guard against NaN, infinity, and out-of-range finite values (Double(Int.max) rounds up to 2^63)
        let timeRemainingMillis = millis >= Double(Int.min) && millis < Double(Int.max) ? Int(millis) : -1000
        let storeProgressLocally = {
            // store update locally as a merged task/progress JSON string
            guard let jsonData = try? JSONEncoder().encode(TaskProgressUpdate(task: task, progress: progress, expectedFileSize: expectedFileSize)) else {
                os_log("Could not store progress update locally", log: log, type: .info)
                return
            }
            storeLocally(namespace: .progressUpdates, taskId: task.taskId, item: jsonData)
        }
        if !postOnBackgroundChannel(
            method: "progressUpdate",
            task: task,
            arg: [progress, expectedFileSize, networkSpeed, timeRemainingMillis] as [Any],
            onMainThreadFailure: storeProgressLocally
        ) {
            storeProgressLocally()
        }
    }
}

/// Record whether [task] supports pause/resume natively
func processCanResume(task: Task, taskCanResume: Bool) {
    if logicalParentId(task: task) != nil {
        return
    }
    BDPlugin.setTaskCanResume(taskId: task.taskId, canResume: taskCanResume)
}

/// Store resume data natively for [task]
func processResumeData(task: Task, resumeData: Data) -> Bool {
    if logicalParentId(task: task) != nil {
        LogicalTaskManager.shared.onSubTaskResumeData(
            subTask: task,
            resumeDataBase64: resumeData.base64EncodedString()
        )
        return true
    }
    let resumeDataAsBase64String = resumeData.base64EncodedString()
    NativeStore.shared.putResumeData(ResumeData(task: task, data: resumeDataAsBase64String))
    return true
}

/// Return the background channel for cummincation to Dart side, or nil
func getBackgroundChannel() -> FlutterMethodChannel? {
    guard let channel = BDPlugin.backgroundChannel else {
        os_log("Could not find background channel", log: log, type: .error)
        return nil
    }
    return channel
}

/// Post method message on backgroundChannel with arguments and return true if this was successful
///
/// [arg] can be a list or a single variable
func postOnBackgroundChannel(
    method: String,
    task: Task,
    arg: Any,
    onMainThreadFailure: (() -> Void)? = nil
) -> Bool {
    guard let channel = BDPlugin.backgroundChannel else {
        os_log("Could not find background channel", log: log, type: .error)
        return false
    }
    guard let jsonString = jsonStringFor(task: task) else {
        os_log("Could not convert task to JSON", log: log, type: .error)
        return false
    }
    let forceFail = BDPlugin.forceFailPostOnBackgroundChannel
    var argsList: [Any?] = [jsonString]
    if arg is [Any?] {
        argsList.append(contentsOf: arg as! [Any?])
    } else {
        argsList.append(arg)
    }
    if Thread.isMainThread {
        DispatchQueue.main.async {
            channel.invokeMethod(method, arguments: argsList, result: { r in
                if forceFail || !((r as? Bool) == true) || BDPlugin.forceFailPostOnBackgroundChannel {
                    onMainThreadFailure?()
                }
            })
        }
        return true
    }
    let resultLock = NSLock()
    var success = false
    updatesQueue.sync {
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.main.async {
            channel.invokeMethod(method, arguments: argsList, result: { (r: Any?) -> Void in
                let ok = !forceFail && !BDPlugin.forceFailPostOnBackgroundChannel && (r as? Bool) == true
                resultLock.withLock {
                    success = ok
                }
                semaphore.signal()
            })
        }
        if semaphore.wait(timeout: .now() + .seconds(5)) == .timedOut {
            os_log("Timed out posting %{public}@ on background channel for taskId %@", log: log, type: .info, method, task.taskId)
        }
    }
    return resultLock.withLock { success }
}

/// Store the [item] locally in [NativeStore] under [namespace], keyed by [taskId]
///
/// [item] is a JsonEncoded Data object
func storeLocally(namespace: NativeStoreNamespace, taskId: String,
                  item: Data) {
    guard let payload = String(data: item, encoding: .utf8) else {
        return
    }
    NativeStore.shared.put(namespace: namespace, key: taskId, payload: payload)
}

/// Returns a JSON string for this Task, or nil
func jsonStringFor(task: Task) -> String? {
    let jsonEncoder = JSONEncoder()
    guard let jsonResultData = try? jsonEncoder.encode(task)
    else {
        return nil
    }
    return String(data: jsonResultData, encoding: .utf8)
}

/// Returns a JSON string for this TaskStatusUpdate, or nil
func jsonStringFor(taskStatusUpdate: TaskStatusUpdate) -> String? {
    let jsonEncoder = JSONEncoder()
    guard let jsonResultData = try? jsonEncoder.encode(taskStatusUpdate)
    else {
        return nil
    }
    return String(data: jsonResultData, encoding: .utf8)
}

/// Returns a Task from the supplied jsonString, or nil
func taskFrom(jsonString: String) -> Task? {
    let decoder = JSONDecoder()
    let task: Task? = try? decoder.decode(Task.self, from: (jsonString).data(using: .utf8)!)
    return task
}

/// Return the task corresponding to the URLSessionTask, or nil if it cannot be matched
///
/// May return a modified version of the task instead of the original stored with the URLSessionTask, e.g.
/// if the filename has changed
func getTaskFrom(urlSessionTask: URLSessionTask) -> Task? {
    guard let jsonData = getTaskJsonStringFrom(urlSessionTask: urlSessionTask)?.data(using: .utf8)
    else {
        return nil
    }
    let decoder = JSONDecoder()
    if let task = try? decoder.decode(Task.self, from: jsonData) {
        let modifiedTask = BDPlugin.propertyLock.withLock({
            BDPlugin.tasksWithModifications[task.taskId]
        })
        return modifiedTask ?? task
    }
    return nil
}

/// Marks the task as modified such that [getTaskFrom] a UrlSession wlll get the modified task, not the one'
/// immutably stored with the urlSession
func storeModifiedTask(task: Task) {
    BDPlugin.propertyLock.withLock({
        BDPlugin.tasksWithModifications[task.taskId] = task
    })
}

/// Returns the taskJsonString contained in the urlSessionTask
func getTaskJsonStringFrom(urlSessionTask: URLSessionTask) -> String? {
    guard let taskDescription = urlSessionTask.taskDescription else {
        return nil
    }
    if taskDescription.contains(separatorString) {
        return taskDescription.components(separatedBy: separatorString)[0]
    }
    return taskDescription
}

/// Return the notificationConfig corresponding to the URLSessionTask, or nil if it cannot be matched
func getNotificationConfigFrom(urlSessionTask: URLSessionTask) -> NotificationConfig? {
    guard let jsonData = getNotificationConfigJsonStringFrom(urlSessionTask: urlSessionTask)?.data(using: .utf8)
    else {
        return nil
    }
    let decoder = JSONDecoder()
    return try? decoder.decode(NotificationConfig.self, from: jsonData)
}


/// Returns the notificationConfigJsonString contained in the urlSessionTask
func getNotificationConfigJsonStringFrom(urlSessionTask: URLSessionTask) -> String? {
    guard let taskDescription = urlSessionTask.taskDescription else {
        return nil
    }
    if taskDescription.contains(separatorString) {
        return taskDescription.components(separatedBy: separatorString)[1]
    }
    return nil
}

/// Returns the URL of the directory where the file for this task is stored
///
/// This is made up of the baseDirectory and the directory fields of the Task
func directoryForTask(task: Task) throws ->  URL {
    let documentsURL: URL
    if task.baseDirectory != BaseDirectory.root.rawValue {
        var dir: FileManager.SearchPathDirectory
        switch task.baseDirectory {
            case 0:
                dir = .documentDirectory
            case 1:
                dir = .cachesDirectory
            case 2:
                dir = .applicationSupportDirectory
            case 3:
                dir = .libraryDirectory
            default:
                dir = .documentDirectory
        }
        documentsURL =
        try FileManager.default.url(for: dir,
                                    in: .userDomainMask,
                                    appropriateFor: nil,
                                    create: true)
    } else {
        documentsURL = URL(fileURLWithPath: "/")
    }
    let cleanDirectory = task.directory.replacingOccurrences(
        of: #"^[/\\]+"#,
        with: "",
        options: .regularExpression
    )
    if cleanDirectory.isEmpty {
        return documentsURL
    }
    if task.baseDirectory != BaseDirectory.root.rawValue {
        let segments = cleanDirectory.components(separatedBy: CharacterSet(charactersIn: "/\\"))
        if segments.contains("..") {
            throw NSError(
                domain: "BackgroundDownloader",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Directory traversal rejected: \(task.directory)"]
            )
        }
    }
    let resolvedURL = documentsURL.appendingPath(cleanDirectory, isDirectory: true)
    if task.baseDirectory != BaseDirectory.root.rawValue && !isDirectoryURL(resolvedURL, withinOrEqual: documentsURL) {
        throw NSError(
            domain: "BackgroundDownloader",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Task directory escapes baseDirectory: \(task.directory)"]
        )
    }
    return resolvedURL
}

/// True if task requires WiFi, based on global and task-specific setting
func taskRequiresWiFi(task: Task) -> Bool {
    return BDPlugin.requireWiFi == .forAllTasks || (BDPlugin.requireWiFi == .asSetByTask && task.requiresWiFi)
}

/**
 * Returns true if there is insufficient space to store a file of length
 * [contentLength]
 *
 * Returns false if [contentLength] <= 0
 * Returns false if configCheckAvailableSpace has not been set, or if available
 * space is greater than that setting
 * Returns true otherwise
 */
func insufficientSpace(contentLength: Int64) -> Bool {
    guard contentLength > 0 else {
        return false
    }
    let checkValue = UserDefaults.standard.integer(forKey: BDPlugin.keyConfigCheckAvailableSpace)
    guard
        // Check if the configCheckAvailableSpace preference is set and is positive
        checkValue > 0,
        let path = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first,
        let available = try? URL(fileURLWithPath: path).resourceValues(forKeys: [URLResourceKey.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    else {
        return false
    }
    // Calculate the total remaining bytes to download
    let remainingBytesToDownload = BDPlugin.propertyLock.withLock( {
        BDPlugin.remainingBytesToDownload.values.reduce(0, +)
    })
    // Return true if there is insufficient space to store the file
    return available - (remainingBytesToDownload + contentLength) < checkValue << 20
}

/// Post result [value] on FlutterResult completer
func postResult(result: FlutterResult?, value: Any) {
    if result != nil {
        result!(value)
    }
}
