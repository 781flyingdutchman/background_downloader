//
//  TransferDispatcher.swift
//  background_downloader
//
//  URLSession task description codec and OS transfer dispatcher on iOS.
//

import Foundation
import os.log

// MARK: - TaskDescriptionCodec

enum ParsedTaskDescription: Equatable {
    case v2(taskId: String, generation: Int64, isSentinel: Bool)
    case legacySentinel(taskId: String)
    case legacyTask(task: Task, notificationConfigJson: String?)
}

struct ResolvedSessionTask {
    let task: Task
    let generation: Int64?
    let notificationConfigJson: String?
    let isSentinel: Bool
    let isLegacy: Bool
    let row: StoredTaskRow?
}

enum TaskDescriptionCodec {
    static let v2Prefix = "bd2:"
    static let v2SentinelPrefix = "bd2:sentinel:"
    static let legacySentinelPrefix = "__bd_logical_schedule__:"

    static func encode(taskId: String, generation: Int64) -> String {
        "\(v2Prefix)\(generation):\(taskId)"
    }

    static func encodeSentinel(taskId: String, generation: Int64) -> String {
        "\(v2SentinelPrefix)\(generation):\(taskId)"
    }

    static func parse(_ description: String?) -> ParsedTaskDescription? {
        guard let description, !description.isEmpty else {
            return nil
        }
        if description.hasPrefix(v2SentinelPrefix) {
            let remainder = description.dropFirst(v2SentinelPrefix.count)
            guard let colonIndex = remainder.firstIndex(of: ":"),
                  let gen = Int64(remainder[..<colonIndex]) else {
                return nil
            }
            let taskId = String(remainder[remainder.index(after: colonIndex)...])
            guard !taskId.isEmpty else { return nil }
            return .v2(taskId: taskId, generation: gen, isSentinel: true)
        }
        if description.hasPrefix(v2Prefix) {
            let remainder = description.dropFirst(v2Prefix.count)
            guard let colonIndex = remainder.firstIndex(of: ":"),
                  let gen = Int64(remainder[..<colonIndex]) else {
                return nil
            }
            let taskId = String(remainder[remainder.index(after: colonIndex)...])
            guard !taskId.isEmpty else { return nil }
            return .v2(taskId: taskId, generation: gen, isSentinel: false)
        }
        if description.hasPrefix(legacySentinelPrefix) {
            let taskId = String(description.dropFirst(legacySentinelPrefix.count))
            guard !taskId.isEmpty else { return nil }
            return .legacySentinel(taskId: taskId)
        }
        let taskJson: String
        let notifJson: String?
        if description.contains(separatorString) {
            let parts = description.components(separatedBy: separatorString)
            taskJson = parts[0]
            notifJson = parts.count > 1 ? parts[1] : nil
        } else {
            taskJson = description
            notifJson = nil
        }
        guard let task = taskFrom(jsonString: taskJson) else {
            return nil
        }
        return .legacyTask(task: task, notificationConfigJson: notifJson)
    }

    static func resolve(
        urlSessionTask: URLSessionTask,
        taskStore: TaskStore = .shared,
        registry: ActiveTransferRegistry = .shared
    ) -> ResolvedSessionTask? {
        resolve(taskDescription: urlSessionTask.taskDescription, taskStore: taskStore, registry: registry)
    }

    static func resolve(
        taskDescription: String?,
        taskStore: TaskStore = .shared,
        registry: ActiveTransferRegistry = .shared
    ) -> ResolvedSessionTask? {
        guard let parsed = parse(taskDescription) else {
            return nil
        }
        switch parsed {
        case .v2(let taskId, let generation, let isSentinel):
            guard let row = taskStore.getTask(taskId: taskId),
                  row.generation == generation,
                  let decoded = registry.modifiedTask(taskId: taskId, generation: generation) ?? taskFrom(jsonString: row.taskJson) else {
                return nil
            }
            return ResolvedSessionTask(
                task: decoded,
                generation: generation,
                notificationConfigJson: row.notificationConfigJson,
                isSentinel: isSentinel,
                isLegacy: false,
                row: row
            )

        case .legacySentinel(let taskId):
            // Migrated v1 scheduled LogicalTask always starts at generation 1.
            guard let row = taskStore.getTask(taskId: taskId),
                  row.generation == 1,
                  row.state == .scheduled,
                  let decoded = taskFrom(jsonString: row.taskJson) else {
                return nil
            }
            return ResolvedSessionTask(
                task: decoded,
                generation: row.generation,
                notificationConfigJson: row.notificationConfigJson,
                isSentinel: true,
                isLegacy: false,
                row: row
            )

        case .legacyTask(let task, let notificationConfigJson):
            if let row = taskStore.getTask(taskId: task.taskId) {
                // If migrated from v1 scheduled/retrying at generation == 1, adopt the row.
                if row.generation == 1 && (row.state == .retrying || row.state == .scheduled) {
                    let effective = registry.modifiedTask(taskId: task.taskId, generation: row.generation)
                        ?? taskFrom(jsonString: row.taskJson)
                        ?? task
                    return ResolvedSessionTask(
                        task: effective,
                        generation: row.generation,
                        notificationConfigJson: row.notificationConfigJson ?? notificationConfigJson,
                        isSentinel: false,
                        isLegacy: false,
                        row: row
                    )
                }
                // Otherwise a v2 operation owns this taskId; fence out legacy completion.
                return nil
            }
            let effective = registry.modifiedTask(taskId: task.taskId, generation: nil) ?? task
            return ResolvedSessionTask(
                task: effective,
                generation: nil,
                notificationConfigJson: notificationConfigJson,
                isSentinel: false,
                isLegacy: true,
                row: nil
            )
        }
    }
}

// MARK: - TransferDispatching

struct DispatchResult {
    let success: Bool
    let updatedTask: Task?

    init(success: Bool, updatedTask: Task? = nil) {
        self.success = success
        self.updatedTask = updatedTask
    }
}

protocol TransferDispatching {
    func dispatch(
        task: Task,
        generation: Int64,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        earliestBeginDate: Date?,
        skipEnqueuedStatusUpdate: Bool
    ) async -> DispatchResult

    func dispatchLogicalSentinel(
        task: Task,
        generation: Int64,
        earliestBeginDate: Date
    ) async -> Bool

    func allSessionTasks() async -> [URLSessionTask]
    func sessionTasks(group: String?) async -> [URLSessionTask]
    func externalActiveCheck(taskId: String) async -> Bool
}

final class URLSessionTransferDispatcher: TransferDispatching {
    private static let fallbackSentinelUrl = URL(string: "https://example.invalid")!

    func dispatch(
        task: Task,
        generation: Int64,
        notificationConfigJsonString: String?,
        resumeDataAsBase64String: String,
        earliestBeginDate: Date?,
        skipEnqueuedStatusUpdate: Bool
    ) async -> DispatchResult {
        UrlSessionDelegate.createUrlSession()
        guard let url = validateUrl(task) else {
            os_log("Invalid url: %@", log: log, type: .info, task.url)
            return DispatchResult(success: false)
        }
        let taskDescription = TaskDescriptionCodec.encode(taskId: task.taskId, generation: generation)
        var baseRequest = URLRequest(url: url)
        baseRequest.httpMethod = task.httpRequestMethod
        for (key, value) in task.headers {
            if !isUploadTask(task: task) ||
                (key.lowercased() != "range" && key.lowercased() != "content-disposition") {
                baseRequest.setValue(value, forHTTPHeaderField: key)
            }
        }
        if taskRequiresWiFi(task: task) {
            baseRequest.allowsCellularAccess = false
        }

        if isParallelDownloadTask(task: task) {
            baseRequest.httpMethod = "HEAD"
            let ok = await scheduleParallelDownload(
                task: task,
                taskDescription: taskDescription,
                baseRequest: baseRequest,
                resumeData: resumeDataAsBase64String,
                skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate
            )
            return DispatchResult(success: ok)
        }

        if isDownloadTask(task: task) || isDataTask(task: task) {
            let resumeData = resumeDataAsBase64String.isEmpty ? nil : Data(base64Encoded: resumeDataAsBase64String)
            guard let urlSession = UrlSessionDelegate.urlSession else {
                return DispatchResult(success: false)
            }
            var request = baseRequest
            if task.post != nil {
                request.httpBody = (task.post ?? "").data(using: task.postIsBinary == true ? .isoLatin1 : .utf8)
            }
            let urlSessionDownloadTask = resumeData == nil
                ? urlSession.downloadTask(with: request)
                : urlSession.downloadTask(withResumeData: resumeData!)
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
            return DispatchResult(success: true)
        }

        // UploadTask
        return await dispatchUpload(
            task: task,
            generation: generation,
            taskDescription: taskDescription,
            baseRequest: baseRequest,
            earliestBeginDate: earliestBeginDate
        )
    }

    private func dispatchUpload(
        task: Task,
        generation: Int64,
        taskDescription: String,
        baseRequest: URLRequest,
        earliestBeginDate: Date?
    ) async -> DispatchResult {
        guard let urlSession = UrlSessionDelegate.urlSession else {
            return DispatchResult(success: false)
        }
        var request = baseRequest
        var updatedTask: Task? = nil

        if isBinaryUploadTask(task: task) {
            os_log("Binary file upload", log: log, type: .debug)
            let fileUrl: URL
            let unpackedFilename = unpack(packedString: task.filename)
            var maybeFileUrl = unpackedFilename.uri
            var filename = unpackedFilename.filename
            if maybeFileUrl == nil {
                guard let directory = try? directoryForTask(task: task) else {
                    os_log("Could not find directory for taskId %@", log: log, type: .info, task.taskId)
                    return DispatchResult(success: false)
                }
                fileUrl = directory.appendingPath(task.filename)
            } else {
                maybeFileUrl = decodeToFileUrl(uri: maybeFileUrl!)
                guard let validFileUrl = maybeFileUrl else {
                    os_log("Could not convert uri to file url for taskId %@", log: log, type: .info, task.taskId)
                    return DispatchResult(success: false)
                }
                guard validFileUrl.scheme == "file" else {
                    os_log("File uri must be file scheme %@", log: log, type: .info, task.taskId)
                    return DispatchResult(success: false)
                }
                if filename == nil {
                    let derivedFilename = URL(fileURLWithPath: validFileUrl.path).lastPathComponent
                    let newTask = task.copyWith(filename: pack(filename: derivedFilename, uri: validFileUrl))
                    ActiveTransferRegistry.shared.setModifiedTask(newTask, generation: generation)
                    updatedTask = newTask
                    filename = derivedFilename
                }
                fileUrl = validFileUrl
            }

            let startedBinaryUploadAccess = fileUrl.startAccessingSecurityScopedResource()
            defer {
                if startedBinaryUploadAccess {
                    fileUrl.stopAccessingSecurityScopedResource()
                }
            }
            guard FileManager.default.fileExists(atPath: fileUrl.path) else {
                os_log("Could not find file %@ for taskId %@", log: log, type: .info, fileUrl.path, task.taskId)
                return DispatchResult(success: false)
            }
            let rawMimeType = task.mimeType?.isEmpty == true
                ? getMimeType(fromFilename: fileUrl.path)
                : task.mimeType ?? "application/octet-stream"
            let sanitizedMimeType = sanitizeHeaderValue(rawMimeType)
            let resolvedMimeType = sanitizedMimeType.isEmpty ? "application/octet-stream" : sanitizedMimeType
            request.setValue(resolvedMimeType, forHTTPHeaderField: "Content-Type")
            let taskContentDisposition = task.headers["Content-Disposition"] ?? task.headers["content-disposition"]
            if taskContentDisposition != "" {
                if taskContentDisposition == nil {
                    if let encodedFilename = filename?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                        request.setValue("attachment; filename=\"\(encodedFilename)\"", forHTTPHeaderField: "Content-Disposition")
                    } else {
                        os_log("Could not encode task.fileName %@", log: log, type: .info, task.filename)
                        return DispatchResult(success: false)
                    }
                } else {
                    request.setValue(sanitizeHeaderValue(taskContentDisposition!), forHTTPHeaderField: "Content-Disposition")
                }
            }
            var uploadFileUrl = fileUrl
            if let rangeHeader = task.headers["Range"] {
                let regex = try? NSRegularExpression(pattern: #"bytes=(\d+)-(\d*)"#)
                let range = NSRange(rangeHeader.startIndex..<rangeHeader.endIndex, in: rangeHeader)
                guard let match = regex?.firstMatch(in: rangeHeader, options: [], range: range),
                      let startRange = Range(match.range(at: 1), in: rangeHeader),
                      let start = UInt64(rangeHeader[startRange]) else {
                    os_log("Invalid Range header %@", log: log, type: .info, rangeHeader)
                    return DispatchResult(success: false)
                }
                let fileSize: UInt64
                do {
                    let attributes = try FileManager.default.attributesOfItem(atPath: fileUrl.path)
                    guard let size = attributes[.size] as? UInt64 else {
                        os_log("Could not get file size", log: log, type: .info)
                        return DispatchResult(success: false)
                    }
                    fileSize = size
                } catch {
                    os_log("Could not get file size", log: log, type: .info)
                    return DispatchResult(success: false)
                }
                let contentLength: UInt64
                if let endRange = Range(match.range(at: 2), in: rangeHeader),
                   let end = UInt64(rangeHeader[endRange]) {
                    guard start <= end && end < fileSize else {
                        os_log("Invalid Range header bounds %@ for file size %llu", log: log, type: .info, rangeHeader, fileSize)
                        return DispatchResult(success: false)
                    }
                    contentLength = end - start + 1
                } else {
                    guard start < fileSize else {
                        os_log("Invalid Range start %@ for file size %llu", log: log, type: .info, rangeHeader, fileSize)
                        return DispatchResult(success: false)
                    }
                    contentLength = fileSize - start
                }
                guard let tempFileUrl = createTempFileWithRange(from: fileUrl, start: start, contentLength: contentLength) else {
                    os_log("Could not create temp file for partial upload", log: log, type: .info)
                    return DispatchResult(success: false)
                }
                BDPlugin.registerTempUploadFile(taskId: task.taskId, url: tempFileUrl)
                uploadFileUrl = tempFileUrl
            }
            let urlSessionUploadTask = urlSession.uploadTask(with: request, fromFile: uploadFileUrl)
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
            return DispatchResult(success: true, updatedTask: updatedTask)
        } else {
            os_log("Multipart file upload", log: log, type: .debug)
            let uploader = Uploader(task: task)
            guard uploader.createMultipartFile() else {
                return DispatchResult(success: false)
            }
            request.setValue("multipart/form-data; boundary=\(uploader.boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue("UTF-8", forHTTPHeaderField: "Accept-Charset")
            request.setValue("Keep-Alive", forHTTPHeaderField: "Connection")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let urlSessionUploadTask = urlSession.uploadTask(with: request, fromFile: uploader.outputFileUrl())
            urlSessionUploadTask.taskDescription = taskDescription
            urlSessionUploadTask.priority = 1 - Float(task.priority) / 10
            if let earliestBeginDate {
                urlSessionUploadTask.earliestBeginDate = earliestBeginDate
            } else if task.options?.hasBeforeStartCallback() == true ||
                task.options?.hasOnStartCallback() == true ||
                task.options?.auth != nil {
                urlSessionUploadTask.earliestBeginDate = Date()
            }
            ActiveTransferRegistry.shared.registerUploader(uploader, forSessionTaskId: urlSessionUploadTask.taskIdentifier)
            BDPlugin.registerTempUploadFile(taskId: task.taskId, url: uploader.outputFileUrl())
            urlSessionUploadTask.resume()
            return DispatchResult(success: true)
        }
    }

    func dispatchLogicalSentinel(
        task: Task,
        generation: Int64,
        earliestBeginDate: Date
    ) async -> Bool {
        UrlSessionDelegate.createUrlSession()
        guard let urlSession = UrlSessionDelegate.urlSession else {
            return false
        }
        let sentinelUrl = validateUrl(task) ?? Self.fallbackSentinelUrl
        var request = URLRequest(url: sentinelUrl)
        if taskRequiresWiFi(task: task) {
            request.allowsCellularAccess = false
        }
        let sentinelTask = urlSession.downloadTask(with: request)
        sentinelTask.taskDescription = TaskDescriptionCodec.encodeSentinel(taskId: task.taskId, generation: generation)
        sentinelTask.priority = 1 - Float(task.priority) / 10
        sentinelTask.earliestBeginDate = earliestBeginDate
        sentinelTask.resume()
        return true
    }

    func allSessionTasks() async -> [URLSessionTask] {
        UrlSessionDelegate.createUrlSession()
        return await UrlSessionDelegate.urlSession?.allTasks ?? []
    }

    func sessionTasks(group: String?) async -> [URLSessionTask] {
        let all = await allSessionTasks()
        guard let group else { return all }
        return all.filter { urlTask in
            guard let resolved = TaskDescriptionCodec.resolve(urlSessionTask: urlTask) else { return false }
            return resolved.task.group == group
        }
    }

    func externalActiveCheck(taskId: String) async -> Bool {
        if ParallelDownloader.getDownload(for: taskId) != nil { return true }
        let tasks = await allSessionTasks()
        return tasks.contains { urlTask in
            (urlTask.state == .running || urlTask.state == .suspended) &&
                TaskDescriptionCodec.resolve(urlSessionTask: urlTask)?.task.taskId == taskId
        }
    }
}
