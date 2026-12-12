//
//  ParallelDownloader.swift
//  background_downloader
//
//  Created on 9/18/23.
//

import Foundation
import os.log

let chunkGroup = "chunk"

func scheduleParallelDownload(task: Task, taskDescription: String, baseRequest: URLRequest, resumeData: String) async -> Bool
{
    let isResume = !resumeData.isEmpty
    if !isResume {
        var effectiveTask = task
        var request = baseRequest
        if effectiveTask.options?.hasBeforeStartCallback() == true {
            if let statusUpdate = await invokeBeforeTaskStartCallback(task: effectiveTask) {
                os_log("TaskId %@ interrupted by beforeTaskStart callback", log: log, type: .info, effectiveTask.taskId)
                processStatusUpdate(task: effectiveTask,
                                    status: statusUpdate.taskStatus,
                                    taskException: statusUpdate.exception,
                                    responseBody: statusUpdate.responseBody,
                                    responseHeaders: statusUpdate.responseHeaders,
                                    responseStatusCode: statusUpdate.responseStatusCode)
                await BDPlugin.currentHoldingQueue()?.taskFinished(effectiveTask)
                return true
            }
        }
        if effectiveTask.options?.hasOnStartCallback() == true || effectiveTask.options?.auth != nil {
            let (modifiedTask, taskWasModified) = await UrlSessionDelegate.instance.getModifiedTask(task: effectiveTask)
            if taskWasModified {
                guard let modifiedUrl = validateUrl(modifiedTask) else {
                    os_log("Invalid url in modified parallel download task", log: log, type: .info)
                    return false
                }
                effectiveTask = modifiedTask
                var updatedRequest = URLRequest(url: modifiedUrl)
                if let existingHeaders = request.allHTTPHeaderFields {
                    for (key, value) in existingHeaders {
                        updatedRequest.setValue(value, forHTTPHeaderField: key)
                    }
                }
                for (key, value) in effectiveTask.headers {
                    updatedRequest.setValue(value, forHTTPHeaderField: key)
                }
                updatedRequest.httpMethod = request.httpMethod
                updatedRequest.allowsCellularAccess = request.allowsCellularAccess
                request = updatedRequest
            }
        }
        // a constant, so the completion handler below can capture it
        let startedTask = effectiveTask
        let session = UrlSessionDelegate.createConfiguredForegroundSession()
        return await withCheckedContinuation { continuation in
            let dataTask = session.dataTask(with: request) { (data, response, error) in
                if let httpResponse = response as? HTTPURLResponse, error == nil {
                    if httpResponse.statusCode == 404 {
                        os_log("URL not found for taskId %@", log: log, type: .info, startedTask.taskId)
                    }
                    else if !ParallelDownloader(task: startedTask).start(responseStatusCode: httpResponse.statusCode, contentLengthFromHeader: Int64(httpResponse.value(forHTTPHeaderField: "Content-Length") ?? "-1") ?? -1, responseHeaders: httpResponse.allHeaderFields ) {
                        os_log("Cannot chunk or enqueue download", log: log, type: .info)
                    } else {
                        _Concurrency.Task {
                            let isHeld = await BDPlugin.currentHoldingQueue()?.isEnqueued(startedTask.taskId) ?? false
                            if !isHeld {
                                // only send .enqueued if we didn't already do that when
                                // enqueueing with the holdingQueue
                                processStatusUpdate(task: startedTask, status: TaskStatus.enqueued)
                            }
                            continuation.resume(returning: true)
                        }
                        return
                    }
                } else {
                    os_log("Error making HEAD request for taskId %@", log: log, type: .info, startedTask.taskId)
                }
                continuation.resume(returning: false)
            }
            dataTask.priority = 1 - Float(startedTask.priority) / 10
            dataTask.resume()
            session.finishTasksAndInvalidate()
        }
    } else {
        // resume
        let parallelDownload = ParallelDownloader(task: task)
        return await parallelDownload.resume(resumeData: resumeData)
    }
}

/**
 / Manages a parallel download
 /
 / A ParallelDownloadTask pings the server to get the content-length of the
 / download, then creates a list of [Chunk]s, each representing a portion
 / of the download.  Each chunk-task has its group set to 'chunk' and
 / has the taskId of the parent ParallelDownloadTask in its
 / [Task.metaData] field.
 / The ParallelDownloader sends 'enqueue' messages back to the NativeDownloader to
 / start each chunk-task, just like any other download task.
 / Messages with group 'chunk' are intercepted in the NativeDownloader,
 / and the update is sent to the ParallelDownloader.
 / In the ParallelDownloader, the update is processed and the new status/progress
 / of the ParallelDownloadTask is determined. If the status/progress has
 / changed, an update is sent and the status is processed (e.g., a complete
 / status triggers the piecing together of the downloaded file from
 / its chunk pieces).
 /
 / Similarly, pause and cancel commands are sent to all chunk tasks before
 / updating the status of the parent ParallelDownloadTask
 */
public class ParallelDownloader: NSObject {
    // downloads is the list of active parallel downloads, used to route child
    // status and progress updates
    private static let downloadsLock = NSLock()
    private static var _downloads: [String : ParallelDownloader] = [:] // keyed by parentTask.taskId

    static func getDownload(for taskId: String) -> ParallelDownloader? {
        downloadsLock.withLock { _downloads[taskId] }
    }

    static func setDownload(_ downloader: ParallelDownloader, for taskId: String) {
        downloadsLock.withLock { _downloads[taskId] = downloader }
    }

    static func removeDownload(for taskId: String) {
        _ = downloadsLock.withLock { _downloads.removeValue(forKey: taskId) }
    }

    static func allDownloads(group: String? = nil) -> [ParallelDownloader] {
        downloadsLock.withLock {
            _downloads.values.filter { group == nil || $0.parentTask.group == group }
        }
    }

    static func allTasks(group: String? = nil) -> [Task] {
        allDownloads(group: group).map { $0.parentTask }
    }

    private let stateLock = NSLock()
    private var retryWorkItems: [String: DispatchWorkItem] = [:]
    private var isFinished = false
    var parentTask: Task
    var chunks: [Chunk] = []
    var parallelDownloadContentLength: Int64 = 0
    var lastTaskStatus: TaskStatus = .enqueued
    var lastProgress: Double = 0
    var nextProgressUpdateTime = Date()
    var taskException: TaskException? = nil
    var responseBody: String? = nil
    var responseHeaders: [AnyHashable : Any]? = nil
    var initialResponseStatusCode: Int? = nil
    
    /// Create a new ParallelDownloader
    init(task:Task) {
        self.parentTask = task
    }
    
    /// Start the parallel download by creating and enqueueing chunks based on
    /// the content length and header fields
    ///
    /// Returns false if start was unsuccessful
    public func start(responseStatusCode: Int, contentLengthFromHeader: Int64, responseHeaders: [AnyHashable: Any]) -> Bool {
        if !(200...206).contains(responseStatusCode) {
            os_log("TaskId %@ returned response code %d", log: log, type: .info, parentTask.taskId, responseStatusCode)
            return false
        }
        initialResponseStatusCode = responseStatusCode // may change due to chunk errors
        self.responseHeaders = responseHeaders
        // get suggested filename if needed
        if parentTask.filename == "?" {
            let newTask = taskWithSuggestedFilenameFromResponseHeaders(task: parentTask, responseHeaders: responseHeaders)
            if newTask.filename != parentTask.filename {
                // store for future replacement, and replace now
                storeModifiedTask(task: newTask)
                parentTask = newTask
            }
        }
        parallelDownloadContentLength = contentLengthFromHeader > 0
            ? contentLengthFromHeader
            : getContentLength(responseHeaders: responseHeaders, task: self.parentTask)
        if parallelDownloadContentLength <= 0 {
            os_log("Server does not provide content length - cannot chunk download. If you know the length, set Range or Known-Content-Length header", log: log, type: .info)
            return false
        }
        if responseHeaders.first(where: { entry in (entry.key as! String).lowercased() == "accept-ranges" && entry.value as! String == "bytes"}) == nil {
            os_log("Server does not accept ranges - cannot chunk download", log: log, type: .info)
            return false
        }
        extractContentType(responseHeaders: responseHeaders, task: self.parentTask)
        ParallelDownloader.setDownload(self, for: parentTask.taskId)
        chunks = createChunks(task: parentTask, contentLength: parallelDownloadContentLength)
        let success = !chunks.isEmpty && enqueueChunkTasks()
        if success {
            processCanResume(task: parentTask, taskCanResume: parentTask.allowPause)
        } else {
            ParallelDownloader.removeDownload(for: parentTask.taskId)
        }
        return success
    }
    
    /// resume: reconstruct [chunks] and enqueue non-complete chunk tasks natively
    func resume(resumeData: String) async -> Bool {
        let decoder = JSONDecoder()
        guard
            let chunkList = try? decoder.decode([Chunk].self, from: resumeData.data(using: .utf8)!)
        else {
            os_log("Could not decode resumeData for taskid %@", log: log, type: .info, parentTask.taskId)
            return false
        }
        for chunk in chunkList where chunk.status != .complete {
            chunk.status = .paused
        }
        stateLock.withLock {
            chunks = chunkList
            parallelDownloadContentLength = chunks.reduce(0, { partialResult, chunk in
                partialResult + chunk.toByte - chunk.fromByte + 1
            })
            lastTaskStatus = .paused
        }
        ParallelDownloader.setDownload(self, for: parentTask.taskId)
        processCanResume(task: parentTask, taskCanResume: parentTask.allowPause)
        var enqueuedChunkIds = [String]()
        for chunk in chunkList where chunk.status != .complete {
            let chunkResumeData = NativeStore.shared.getResumeData(taskId: chunk.task.taskId)?.data ?? ""
            let ok = await BDPlugin.instance.enqueueChunkTask(
                chunkTask: chunk.task,
                resumeDataAsBase64String: chunkResumeData
            )
            if ok {
                enqueuedChunkIds.append(chunk.task.taskId)
            } else {
                if !enqueuedChunkIds.isEmpty {
                    _ = await BDPlugin.instance.cancelTasksNatively(taskIds: enqueuedChunkIds)
                }
                ParallelDownloader.removeDownload(for: parentTask.taskId)
                return false
            }
        }
        return true
    }
    
    /// Returns a list of chunk information for this task, and sets
    /// [parallelDownloadContentLength] to the total length of the download
    ///
    /// Throws a StateError if any information is missing, which should lead
    /// to a failure of the [ParallelDownloadTask]
    func createChunks(task: Task, contentLength: Int64) -> [Chunk] {
        let requestedChunks = (task.urls?.count ?? 0) * (task.chunks ?? 0)
        if requestedChunks <= 0 {
            os_log("Invalid chunk count %d - cannot chunk download", log: log, type: .info, requestedChunks)
            return []
        }
        if contentLength <= 0 {
            os_log("Server does not provide content length - cannot chunk download", log: log, type: .info)
            return []
        }
        parallelDownloadContentLength = contentLength
        let actualChunks = min(Int64(requestedChunks), contentLength)
        let baseSize = contentLength / actualChunks
        let remainder = contentLength % actualChunks
        var offset: Int64 = 0
        var chunksList: [Chunk] = []
        for i in 0..<Int(actualChunks) {
            let size = baseSize + (Int64(i) < remainder ? 1 : 0)
            let from = offset
            let to = offset + size - 1
            offset += size
            chunksList.append(Chunk(
                parentTask: task,
                url: task.urls![i % task.urls!.count],
                filename: "\(Int.random(in: 1..<1 << 32))",
                fromByte: from,
                toByte: to))
        }
        return chunksList
    }
    
    /// Enqueues all chunk tasks and returns true if successful
    ///
    /// Enqueue request is posted to Dart side
    func enqueueChunkTasks() -> Bool {
        let jsonEncoder = JSONEncoder()
        for chunk in chunks {
            guard let taskAsJsonData = try? jsonEncoder.encode(chunk.task)
            else {
                return false
            }
            if !postOnBackgroundChannel(method: "enqueueChild", task: parentTask, arg: String(data: taskAsJsonData, encoding: .utf8) as Any) {
                os_log("Could not enqueue child task for chunk", log: log, type: .info)
                return false
            }
        }
        return true
    }
    
    /// Process incoming [status] update for a chunk with [chunkTaskId]
    ///
    /// If status is failure, may include [taskException] and [responseBody]
    func chunkStatusUpdate(chunkTaskId: String, status: TaskStatus, taskException: TaskException?, responseBody: String?) {
        let shouldRetry: (chunk: Chunk, waitTimeSeconds: Int)? = stateLock.withLock {
            guard !isFinished, let chunk = chunks.first(where: { $0.task.taskId == chunkTaskId }) else {
                return nil
            }
            if status == .failed && chunk.task.retriesRemaining > 0 {
                chunk.task.retriesRemaining -= 1
                let waitTimeSeconds = 2 << min(chunk.task.retries - chunk.task.retriesRemaining - 1, 8)
                return (chunk, waitTimeSeconds)
            }
            return nil
        }
        if let retry = shouldRetry {
            os_log("Chunk with taskId %@ failed, waiting %d seconds to retry; %d retries remaining", log: log, type: .info, retry.chunk.task.taskId, retry.waitTimeSeconds, retry.chunk.task.retriesRemaining)
            var workItem: DispatchWorkItem!
            workItem = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let canProceed = self.stateLock.withLock { () -> Bool in
                    _ = self.retryWorkItems.removeValue(forKey: chunkTaskId)
                    return !self.isFinished && !(workItem?.isCancelled ?? true)
                }
                guard canProceed else { return }
                guard let chunkTaskJson = jsonStringFor(task: retry.chunk.task),
                      postOnBackgroundChannel(
                        method: "enqueueChild",
                        task: self.parentTask,
                        arg: chunkTaskJson
                      ) else {
                    self.chunkStatusUpdate(chunkTaskId: chunkTaskId, status: .failed, taskException: taskException, responseBody: responseBody)
                    return
                }
            }
            let scheduled = stateLock.withLock { () -> Bool in
                guard !isFinished else { return false }
                retryWorkItems[chunkTaskId]?.cancel()
                retryWorkItems[chunkTaskId] = workItem
                return true
            }
            if scheduled {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(retry.waitTimeSeconds), execute: workItem)
            }
            return
        }
        // no retry
        let newStatusUpdate: TaskStatus? = stateLock.withLock {
            guard !isFinished, let chunk = chunks.first(where: { $0.task.taskId == chunkTaskId }) else {
                return nil
            }
            retryWorkItems.removeValue(forKey: chunkTaskId)?.cancel()
            return updateChunkStatus(chunk: chunk, status: status)
        }
        if let newStatusUpdate = newStatusUpdate {
            switch newStatusUpdate {
                case .running:
                    processStatusUpdate(task: parentTask, status: .running)
                case .complete:
                    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                        guard let self = self else { return }
                        let stitchResult = self.stitchChunks()
                        if stitchResult == TaskStatus.complete {
                            os_log("Finished task with id %@", log: log, type: .info, self.parentTask.taskId)
                        }
                        self.finishTask(status: stitchResult)
                    }
                case .failed:
                    stateLock.withLock {
                        self.taskException = taskException
                    }
                    cancelAllChunkTasks()
                    finishTask(status: .failed)
                case .notFound:
                    stateLock.withLock {
                        self.responseBody = responseBody
                    }
                    cancelAllChunkTasks()
                    finishTask(status: .notFound)
                default:
                    // ignore all other status updates
                    break
            }
        }
    }
    
    /// Process incoming [progress] update for a chunk with [chunkTaskId].
    ///
    /// Recalculates overall task progress (based on the average of the chunk
    /// task progress) and sends an updatre to the Dart isde and updates the
    /// notification at the appropriate interval
    func chunkProgressUpdate(chunkTaskId: String, progress: Double) {
        let update: (parentProgress: Double, contentLength: Int64)? = stateLock.withLock {
            guard !isFinished, let chunk = chunks.first(where: { $0.task.taskId == chunkTaskId }) else {
                return nil // chunk is not part of this parent task
            }
            guard progress > 0 && progress < 1 else {
                return nil
            }
            return (updateChunkProgress(chunk: chunk, progress: progress), parallelDownloadContentLength)
        }
        if let update = update {
            let totalBytesDone = Int64(update.parentProgress * Double(update.contentLength))
            updateProgress(task: parentTask, totalBytesExpected: update.contentLength, totalBytesDone: totalBytesDone)
        }
    }
    
    /// Update the status for this chunk, and return the status for the parent task
    /// as derived from the sum of the child tasks, or null if undefined
    ///
    /// The updates are received from the NativeDownloader, which intercepts
    /// status updates for the chunkGroup
    private func updateChunkStatus(chunk: Chunk, status: TaskStatus) -> TaskStatus? {
        chunk.status = status
        let parentStatus = parentTaskStatus()
        if let parentStatus = parentStatus, parentStatus != lastTaskStatus {
            lastTaskStatus = parentStatus
            return parentStatus
        }
        return nil
    }
    
    /// Returns the [TaskStatus] for the parent of this chunk, as derived from
    /// the 'sum' of the child tasks, or nil if undetermined
    ///
    /// The updates are received from the NativeDownloader, which intercepts
    /// status updates for the chunkGroup
    private func parentTaskStatus() -> TaskStatus? {
        if chunks.first(where: { $0.status == .failed }) != nil {
            return .failed
        }
        if chunks.first(where: { $0.status == .notFound }) != nil {
            return .notFound
        }
        if chunks.contains(where: { $0.status == .running }) {
            return .running // at least one chunk task is running
        }
        if chunks.allSatisfy({ $0.status == .complete }) {
            return .complete
        }
        return nil
    }
    
    /// Updates the chunk's progress and returns the average progress
    ///
    /// Returns the [progress] for the parent of this chunk, as derived from
    /// its children by averaging
    private func updateChunkProgress(chunk: Chunk, progress: Double) -> Double {
        chunk.progress = progress
        guard !chunks.isEmpty else { return 0.0 }
        return chunks.reduce(into: 0.0) { previousValue, chunk in
            previousValue += chunk.progress
        } / Double(chunks.count)
    }

    private func removeChunkFiles() {
        let chunksSnapshot = stateLock.withLock { chunks }
        let fileManager = FileManager.default
        for chunk in chunksSnapshot {
            if let chunkPath = getFilePath(for: chunk.task), fileManager.fileExists(atPath: chunkPath) {
                try? fileManager.removeItem(atPath: chunkPath)
            }
        }
    }
    
    /// Stitch all chunks together into one file, per the [parentTask]
    private func stitchChunks() -> TaskStatus {
        guard let outputFilePath = getFilePath(for: parentTask) else {
            os_log("Invalid destination path for parallel download taskId %@", log: log, type: .error, parentTask.taskId)
            removeChunkFiles()
            return TaskStatus.failed
        }
        let fileManager = FileManager.default
        let outputFile = URL(fileURLWithPath: outputFilePath)
        if parentTask.baseDirectory != BaseDirectory.root.rawValue,
           let targetDir = try? directoryForTask(task: parentTask),
           !isFileURL(outputFile, within: targetDir) {
            os_log("Parallel download destination escapes target directory: %@", log: log, type: .error, outputFilePath)
            removeChunkFiles()
            return TaskStatus.failed
        }
        let sortedChunks = stateLock.withLock { chunks.sorted(by: { $0.fromByte < $1.fromByte }) }
        var stitchSucceeded = false
        defer {
            if !stitchSucceeded {
                try? fileManager.removeItem(at: outputFile)
            }
            removeChunkFiles()
        }
        do {
            let parentDir = outputFile.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            if fileManager.fileExists(atPath: outputFilePath) {
                try fileManager.removeItem(at: outputFile)
            }
            guard fileManager.createFile(atPath: outputFilePath, contents: nil) else {
                throw NSError(domain: "ParallelDownloader", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create destination file"])
            }
            let outputFileHandle = try FileHandle(forWritingTo: outputFile)
            defer {
                try? outputFileHandle.close()
            }
            for chunk in sortedChunks {
                guard let filePath = getFilePath(for: chunk.task) else {
                    throw NSError(domain: "ParallelDownloader", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid chunk file path"])
                }
                let fileHandle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
                defer {
                    try? fileHandle.close()
                }
                while true {
                    let shouldContinue = try autoreleasepool { () -> Bool in
                        guard let data = try fileHandle.read(upToCount: 65536), !data.isEmpty else {
                            return false
                        }
                        try outputFileHandle.write(contentsOf: data)
                        return true
                    }
                    if !shouldContinue {
                        break
                    }
                }
            }
            if UserDefaults.standard.bool(forKey: BDPlugin.keyConfigExcludeFromCloudBackup) {
                var mutableOutputFile = outputFile
                try mutableOutputFile.setCloudBackup(exclude: true)
            }
            stitchSucceeded = true
        } catch {
            os_log("Error stitching chunks: %@", log: log, type: .info, error.localizedDescription)
            stateLock.withLock {
                taskException = TaskException(type: .fileSystem, description: "Error stitching chunks: \(error.localizedDescription)")
            }
            return .failed
        }
        return .complete
    }
    
    /// Cancel this task
    ///
    /// Cancels all chunk tasks and completes the task with [TaskStatus.canceled]
    func cancelTask() {
        stateLock.withLock {
            for workItem in retryWorkItems.values {
                workItem.cancel()
            }
            retryWorkItems.removeAll()
        }
        cancelAllChunkTasks()
        finishTask(status: .canceled)
    }
    
    /// Pause this task
    ///
    /// Pauses all non-complete chunk tasks natively
    func pauseTask() async -> Bool {
        let chunksToPause: [Chunk] = stateLock.withLock {
            for workItem in retryWorkItems.values {
                workItem.cancel()
            }
            retryWorkItems.removeAll()
            return chunks.filter { $0.status != .complete }
        }
        for chunk in chunksToPause {
            _ = await BDPlugin.instance.pauseSingleTask(taskId: chunk.task.taskId)
        }
        let chunksData: Data? = stateLock.withLock {
            try? JSONEncoder().encode(chunks)
        }
        guard
            let chunksData = chunksData,
            let chunksJsonString = String(data: chunksData, encoding: .utf8)
        else {
            return false
        }
        NativeStore.shared.putResumeData(ResumeData(task: parentTask, data: chunksJsonString))
        finishTask(status: .paused)
        return true
    }
    
    /// Cancel the tasks associated with each chunk natively
    private func cancelAllChunkTasks() {
        let chunkTasks = stateLock.withLock { chunks.map { $0.task } }
        let chunkIds = chunkTasks.map { $0.taskId }
        _Concurrency.Task {
            _ = await BDPlugin.instance.cancelTasksNatively(taskIds: chunkIds)
            for chunkTask in chunkTasks {
                NativeStore.shared.deleteResumeData(taskId: chunkTask.taskId)
                if let chunkPath = getFilePath(for: chunkTask) {
                    try? FileManager.default.removeItem(atPath: chunkPath)
                }
            }
        }
    }
    
    /// Finish the [ParallelDownloadTask] by posting a statusUpdate and clearning up
    private func finishTask(status: TaskStatus) {
        let (shouldFinish, capturedException, capturedBody, capturedHeaders) = stateLock.withLock { () -> (Bool, TaskException?, String?, [AnyHashable: Any]?) in
            guard !isFinished else {
                return (false, nil, nil, nil)
            }
            isFinished = true
            for workItem in retryWorkItems.values {
                workItem.cancel()
            }
            retryWorkItems.removeAll()
            return (true, taskException, responseBody, responseHeaders)
        }
        guard shouldFinish else { return }
        if status != .complete && status != .paused {
            removeChunkFiles()
        }
        let taskId = parentTask.taskId
        let (mimeType, charSet) = BDPlugin.propertyLock.withLock({
            (BDPlugin.mimeTypes[taskId], BDPlugin.charSets[taskId])
        })
        var responseStatusCode: Int? = nil
        switch status {
            case .complete:
                responseStatusCode = initialResponseStatusCode
                
            case .notFound:
                responseStatusCode = 404
                
            default:
                responseStatusCode = nil
        }
        processStatusUpdate(task: parentTask, status: status, taskException: capturedException, responseBody: capturedBody, responseHeaders: capturedHeaders, responseStatusCode: responseStatusCode, mimeType: mimeType, charSet: charSet)
        if status != .paused {
            BDPlugin.propertyLock.withLock({
                BDPlugin.mimeTypes.removeValue(forKey: taskId)
                BDPlugin.charSets.removeValue(forKey: taskId)
                BDPlugin.tasksWithModifications.removeValue(forKey: taskId)
            })
        }
        ParallelDownloader.removeDownload(for: taskId)
        if let hq = BDPlugin.currentHoldingQueue() {
            let task = self.parentTask
            _Concurrency.Task {
                await hq.taskFinished(task)
            }
        }
    }
}

/// Represents one chunk of a parallel download
///
/// Initialized to a specific range of the parent task.
/// Holds state (status and progress) of the chunk
public class Chunk: NSObject, Codable {
    let parentTaskId: String
    let url: String
    let filename: String
    let fromByte: Int64
    let toByte: Int64
    var task: Task
    var status: TaskStatus = TaskStatus.enqueued
    var progress = 0.0
    
    
    init(parentTask: Task, url: String, filename: String, fromByte: Int64, toByte: Int64) {
        self.parentTaskId = parentTask.taskId
        self.url = url
        self.filename = filename
        self.fromByte = fromByte
        self.toByte = toByte
        var headers = parentTask.headers
        headers["Range"] = "bytes=\(fromByte)-\(toByte)"
        let jsonEncoder = JSONEncoder()
        let data = try? jsonEncoder.encode(["parentTaskId": self.parentTaskId, "from": String(fromByte), "to": String(toByte)])
        let metaData = data != nil ? String(data: data!, encoding: .utf8) ?? "" : ""
        self.task = Task(url: url, filename: filename, headers: headers, baseDirectory: BaseDirectory.temporary.rawValue, group: chunkGroup, updates: Chunk.updatesBasedOnParent(parentTask), retries: parentTask.retries, retriesRemaining: parentTask.retries, allowPause: parentTask.allowPause, priority: parentTask.priority, metaData: metaData, taskType: "DownloadTask")
    }
    
    /// Returns [Updates] enum rawValue based on its parent
    static func updatesBasedOnParent(_ parentTask: Task) -> Int {
        return parentTask.updates == Updates.none.rawValue || parentTask.updates == Updates.statusChange.rawValue ? Updates.statusChange.rawValue : Updates.statusChangeAndProgressUpdates.rawValue
    }
}
