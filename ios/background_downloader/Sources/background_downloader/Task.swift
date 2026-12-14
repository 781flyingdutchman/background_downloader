//
//  Task.swift
//  background_downloader
//
//  Created on 3/4/23.
//

import Foundation


/// Partial version of the Dart side DownloadTask, only used for background loading
///
/// Consistent with Android and Dart, equality (`==`) and hashing (`hash(into:)`)
/// are based on `taskId` only, ignoring all other fields. Native iOS callers
/// (e.g. ActivityKit / SwiftUI consumers using `BDPlugin.onNativeTaskStatusChange`
/// or `BDPlugin.onNativeTaskProgressChange`) must account for the fact that two
/// `Task` instances with the same `taskId` compare equal even if other properties
/// (such as `filename`, `url`, or `retriesRemaining`) have changed.
public struct Task : Encodable, Hashable, @unchecked Sendable {
    public var taskId: String = "\(Int.random(in: 1..<(1 << 32)))"
    public var url: String
    public var urls: [String]? = []
    public var filename: String
    public var headers: [String:String] = [:]
    public var httpRequestMethod: String = "GET"
    public var chunks: Int? = 1
    public var post: String?
    public var postIsBinary: Bool?
    public var fileField: String?
    public var mimeType: String?
    public var fields: [String:String]?
    public var directory: String = ""
    public var baseDirectory: Int
    public var group: String
    public var updates: Int
    public var requiresWiFi: Bool = false
    public var retries: Int = 0
    public var retriesRemaining: Int = 0
    public var allowPause: Bool = false
    public var priority: Int = 5
    public var metaData: String = ""
    public var displayName: String = ""
    public var creationTime: Int64 = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    var options: TaskOptions?
    var transferHints: [Int]?
    var stallTimeout: Int64?
    public var taskType: String
    public var protocolName: String? = nil

    enum CodingKeys: String, CodingKey {
        case taskId
        case url
        case urls
        case filename
        case headers
        case httpRequestMethod
        case chunks
        case post
        case postIsBinary
        case fileField
        case mimeType
        case fields
        case directory
        case baseDirectory
        case group
        case updates
        case requiresWiFi
        case retries
        case retriesRemaining
        case allowPause
        case priority
        case metaData
        case displayName
        case creationTime
        case options
        case transferHints
        case stallTimeout
        case taskType
        case protocolName = "protocol"
    }

    /// An equality test on a [Task] is a test on the [taskId] only
    public static func == (lhs: Task, rhs: Task) -> Bool {
        return lhs.taskId == rhs.taskId
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(taskId)
    }
}

extension Task: Decodable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        taskId = try container.decodeIfPresent(String.self, forKey: .taskId)
            ?? "\(Int.random(in: 1..<(1 << 32)))"
        url = try container.decode(String.self, forKey: .url)
        urls = try container.decodeIfPresent([String].self, forKey: .urls) ?? []
        filename = try container.decodeIfPresent(String.self, forKey: .filename) ?? ""
        headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        httpRequestMethod = try container.decodeIfPresent(String.self, forKey: .httpRequestMethod) ?? "GET"
        chunks = try container.decodeIfPresent(Int.self, forKey: .chunks) ?? 1
        post = try container.decodeIfPresent(String.self, forKey: .post)
        postIsBinary = try container.decodeIfPresent(Bool.self, forKey: .postIsBinary)
        fileField = try container.decodeIfPresent(String.self, forKey: .fileField)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        fields = try container.decodeIfPresent([String: String].self, forKey: .fields)
        directory = try container.decodeIfPresent(String.self, forKey: .directory) ?? ""
        baseDirectory = try container.decodeIfPresent(Int.self, forKey: .baseDirectory) ?? 0
        group = try container.decodeIfPresent(String.self, forKey: .group) ?? "default"
        updates = try container.decodeIfPresent(Int.self, forKey: .updates) ?? 0
        requiresWiFi = try container.decodeIfPresent(Bool.self, forKey: .requiresWiFi) ?? false
        retries = try container.decodeIfPresent(Int.self, forKey: .retries) ?? 0
        retriesRemaining = try container.decodeIfPresent(Int.self, forKey: .retriesRemaining) ?? 0
        allowPause = try container.decodeIfPresent(Bool.self, forKey: .allowPause) ?? false
        priority = try container.decodeIfPresent(Int.self, forKey: .priority) ?? 5
        metaData = try container.decodeIfPresent(String.self, forKey: .metaData) ?? ""
        displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        creationTime = try container.decodeIfPresent(Int64.self, forKey: .creationTime)
            ?? Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        options = try container.decodeIfPresent(TaskOptions.self, forKey: .options)
        transferHints = try container.decodeIfPresent([Int].self, forKey: .transferHints)
        stallTimeout = try container.decodeIfPresent(Int64.self, forKey: .stallTimeout)
        taskType = try container.decode(String.self, forKey: .taskType)
        protocolName = try container.decodeIfPresent(String.self, forKey: .protocolName)
    }
}

extension Task {
    func copyWith(taskId: String? = nil,
                  url: String? = nil,
                  urls: [String]? = nil,
                  filename: String? = nil,
                  headers: [String:String]? = nil,
                  httpRequestMethod: String? = nil,
                  chunks: Int? = nil,
                  post: String? = nil,
                  fileField: String? = nil,
                  mimeType: String? = nil,
                  fields: [String:String]? = nil,
                  directory: String? = nil,
                  baseDirectory: Int? = nil,
                  group: String? = nil,
                  updates: Int? = nil,
                  requiresWiFi: Bool? = nil,
                  retries: Int? = nil,
                  retriesRemaining: Int? = nil,
                  allowPause: Bool? = nil,
                  priority: Int? = nil,
                  metaData: String? = nil,
                  displayName: String? = nil,
                  creationTime: Int64? = nil,
                  options: TaskOptions? = nil,
                  transferHints: [Int]? = nil,
                  stallTimeout: Int64? = nil,
                  taskType: String? = nil,
                  protocolName: String? = nil) -> Task {
        
        var copiedTask = self
        
        if let taskId = taskId {
            copiedTask.taskId = taskId
        }
        
        if let url = url {
            copiedTask.url = url
        }
        
        if let urls = urls {
            copiedTask.urls = urls
        }
        
        if let filename = filename {
            copiedTask.filename = filename
        }
        
        if let headers = headers {
            copiedTask.headers = headers
        }
        
        if let httpRequestMethod = httpRequestMethod {
            copiedTask.httpRequestMethod = httpRequestMethod
        }
        
        if let chunks = chunks {
            copiedTask.chunks = chunks
        }
        
        if let post = post {
            copiedTask.post = post
        }
        
        if let fileField = fileField {
            copiedTask.fileField = fileField
        }
        
        if let mimeType = mimeType {
            copiedTask.mimeType = mimeType
        }
        
        if let fields = fields {
            copiedTask.fields = fields
        }
        
        if let directory = directory {
            copiedTask.directory = directory
        }
        
        if let baseDirectory = baseDirectory {
            copiedTask.baseDirectory = baseDirectory
        }
        
        if let group = group {
            copiedTask.group = group
        }
        
        if let updates = updates {
            copiedTask.updates = updates
        }
        
        if let requiresWiFi = requiresWiFi {
            copiedTask.requiresWiFi = requiresWiFi
        }
        
        if let retries = retries {
            copiedTask.retries = retries
        }
        
        if let retriesRemaining = retriesRemaining {
            copiedTask.retriesRemaining = retriesRemaining
        }
        
        if let allowPause = allowPause {
            copiedTask.allowPause = allowPause
        }
        
        if let priority = priority {
            copiedTask.priority = priority
        }
        
        if let metaData = metaData {
            copiedTask.metaData = metaData
        }
        
        if let displayName = displayName {
            copiedTask.displayName = displayName
        }
        
        if let creationTime = creationTime {
            copiedTask.creationTime = creationTime
        }
        
        if let options = options {
            copiedTask.options = options
        }
        
        if let transferHints = transferHints {
            copiedTask.transferHints = transferHints
        }
        
        if let stallTimeout = stallTimeout {
            copiedTask.stallTimeout = stallTimeout
        }
        
        if let taskType = taskType {
            copiedTask.taskType = taskType
        }
        
        if let protocolName = protocolName {
            copiedTask.protocolName = protocolName
        }
        
        return copiedTask
    }
}

/// Base directory in which files will be stored, based on their relative
/// path.
///
/// These correspond to the directories provided by the path_provider package
enum BaseDirectory: Int {
    case applicationDocuments, // getApplicationDocumentsDirectory()
         temporary, // getTemporaryDirectory()
         applicationSupport, // getApplicationSupportDirectory()
         applicationLibrary, // getLibraryDirectory()
         root // system root
}

/// Type of  updates requested for a group of downloads
enum Updates: Int {
    case none,  // no status or progress updates
         statusChange, // only calls upon change in DownloadTaskStatus
         progressUpdates, // only calls for progress
         statusChangeAndProgressUpdates // calls also for progress along the way
}

/// Options attached to a sub-task spawned by a [LogicalTask] handler
struct SubTaskOptions : Codable, Hashable {
    var parentTaskId: String
    var progressWeight: Double?
}

/// Holds various options related to the task that are not included in the
/// task's properties, as they are rare
struct RetryConfig: Codable, Hashable {
    var resetRetriesOnProgress: Bool = true
    var minProgressBytes: Int64 = 1 << 20
    var maxTotalRetries: Int = 25
    var firstRetryDelayMs: Int64 = 2000
    var maxRetryDelayMs: Int64 = 512000
    var jitter: Double = 0.0

    init(
        resetRetriesOnProgress: Bool = true,
        minProgressBytes: Int64 = 1 << 20,
        maxTotalRetries: Int = 25,
        firstRetryDelayMs: Int64 = 2000,
        maxRetryDelayMs: Int64 = 512000,
        jitter: Double = 0.0
    ) {
        self.resetRetriesOnProgress = resetRetriesOnProgress
        self.minProgressBytes = minProgressBytes
        self.maxTotalRetries = maxTotalRetries
        self.firstRetryDelayMs = firstRetryDelayMs
        self.maxRetryDelayMs = maxRetryDelayMs
        self.jitter = jitter
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resetRetriesOnProgress = try container.decodeIfPresent(Bool.self, forKey: .resetRetriesOnProgress) ?? true
        minProgressBytes = try container.decodeIfPresent(Int64.self, forKey: .minProgressBytes) ?? (1 << 20)
        maxTotalRetries = try container.decodeIfPresent(Int.self, forKey: .maxTotalRetries) ?? 25
        firstRetryDelayMs = try container.decodeIfPresent(Int64.self, forKey: .firstRetryDelayMs) ?? 2000
        maxRetryDelayMs = try container.decodeIfPresent(Int64.self, forKey: .maxRetryDelayMs) ?? 512000
        jitter = try container.decodeIfPresent(Double.self, forKey: .jitter) ?? 0.0
    }
}

struct TaskOptions : Codable, Hashable {
    var beforeTaskStartRawHandle: Int64?
    var onTaskStartRawHandle: Int64?
    var onTaskFinishedRawHandle: Int64?
    var auth: Auth?
    var subTaskOptions: SubTaskOptions? = nil
    var earliestStartTime: Int64? = nil
    var startAfterTaskIds: [String]? = nil
    var startAfterRequires: Int? = nil
    var retryConfig: RetryConfig? = nil
    
    /// Return a copy with [subTaskOptions] set
    func withSubTaskOptions(_ subTaskOptions: SubTaskOptions) -> TaskOptions {
        return TaskOptions(
            beforeTaskStartRawHandle: beforeTaskStartRawHandle,
            onTaskStartRawHandle: onTaskStartRawHandle,
            onTaskFinishedRawHandle: onTaskFinishedRawHandle,
            auth: auth,
            subTaskOptions: subTaskOptions,
            earliestStartTime: earliestStartTime,
            startAfterTaskIds: startAfterTaskIds,
            startAfterRequires: startAfterRequires,
            retryConfig: retryConfig
        )
    }
    
    /// True if [TaskOptions] contains a callback for beforeTaskStart
    func hasBeforeStartCallback() -> Bool {
        beforeTaskStartRawHandle != nil
    }
    
    /// True if [TaskOptions] contains a callback for onTaskStart
    func hasOnStartCallback() -> Bool {
        onTaskStartRawHandle != nil
    }
    
    /// True if [TaskOptions] contains a callback that must be called after the task finishes
    func hasOnFinishedCallback() -> Bool {
        onTaskFinishedRawHandle != nil
    }
}

/// Defines a set of possible states which a [DownloadTask] can be in.
public enum TaskStatus: Int, Codable {
    case enqueued,
         running,
         complete,
         notFound,
         failed,
         canceled,
         waitingToRetry,
         paused
}

/** Holds data associated with a task status update, for local storage */
public struct TaskStatusUpdate: Codable {
    public var task: Task
    public var taskStatus: TaskStatus
    public var exception: TaskException?
    public var responseBody: String?
    public var responseStatusCode: Int?
    public var responseHeaders: [String: String]?
    public var mimeType: String?
    public var charSet: String?
    
    func argList() -> [Any?] {
        let finalState = isFinalState(status: taskStatus)
        return taskStatus == .failed
        ? [taskStatus.rawValue,
           exception?.type.rawValue,
           exception?.description,
           exception?.httpResponseCode,
           responseBody]
        : [taskStatus.rawValue,
           finalState ? responseBody : nil,
           finalState ? responseHeaders : nil,
           (taskStatus == .complete || taskStatus == .notFound) ? responseStatusCode : nil,
           finalState ? mimeType : nil,
           finalState ? charSet : nil]
    }
}

/** Holds data associated with a task progress update, for local storage */
struct TaskProgressUpdate: Encodable {
    var task: Task
    var progress: Double
    var expectedFileSize: Int64
}

/** Holds data associated with a resume, for local storage */
struct ResumeData: Codable {
    var task: Task
    var data: String
}

/// The type of [TaskException]
public enum ExceptionType: String, Codable {
    case
    
    // General error
    general = "TaskException",
    
    
    // Could not save or find file, or create directory
    fileSystem = "TaskFileSystemException",
    
    // URL incorrect
    url = "TaskUrlException",
    
    // Connection problem, eg host not found, timeout
    connection = "TaskConnectionException",
    
    // Could not resume or pause task
    resume = "TaskResumeException",
    
    // Invalid HTTP response
    httpResponse = "TaskHttpException"
}

/**
 * Contains error information associated with a failed [Task]
 *
 * The [type] categorizes the error
 * The [httpResponseCode] is only valid if >0 and may offer details about the
 * nature of the error
 * The [description] is typically taken from the platform-generated
 * error message, or from the plugin. The localization is undefined
 */
public struct TaskException : Codable {
    public var type: ExceptionType
    public var httpResponseCode: Int = -1
    public var description: String

    public init(type: ExceptionType, httpResponseCode: Int = -1, description: String) {
        self.type = type
        self.httpResponseCode = httpResponseCode
        self.description = description
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decodeIfPresent(ExceptionType.self, forKey: .type) ?? .general
        httpResponseCode = try container.decodeIfPresent(Int.self, forKey: .httpResponseCode) ?? -1
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
    }
}

func taskException(jsonString: String) -> TaskException {
    if let jsonMap = try! JSONSerialization.jsonObject(with: jsonString.data(using: .utf8)!, options: []) as? [String: Any] {
        return TaskException(type: ExceptionType(rawValue: jsonMap["type"] as! String) ?? ExceptionType.general
                             , httpResponseCode: jsonMap["httpResponseCode"] as? Int ?? -1, description:  jsonMap["description"] as! String  )
    }
    return TaskException(type: .general, description: "Unknown error")
}
