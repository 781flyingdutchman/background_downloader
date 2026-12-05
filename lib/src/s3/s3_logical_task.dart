import 'dart:async';
import 'dart:convert';

import '../exceptions.dart';
import '../file_downloader.dart';
import '../logical_task/logical_task_context.dart';
import '../logical_task/logical_task_handler.dart';
import '../logical_task/logical_task_models.dart';
import '../models.dart';
import '../options/task_options.dart';
import '../task.dart';
import '../upload_protocols/upload_protocol_utils.dart';
import '../utils.dart';

/// Protocol identifier for AWS S3 (and S3-compatible) multipart upload
/// [LogicalTask]s.
const s3Protocol = 's3_multipart';

/// Lifecycle phase of an S3 multipart child sub-task, stored in
/// [Task.metaData] so [TaskOptions.onTaskStart] / [Auth.onAuthCallback] hooks
/// can mint or refresh pre-signed URLs per operation.
enum S3SubTaskPhase { initiate, uploadPart, complete }

/// Metadata attached to every S3 multipart child sub-task's [Task.metaData].
///
/// Use [S3SubTaskMeta.tryParse] inside a `TaskOptions(onTaskStart: ...)`
/// callback to inspect which phase and part number is about to execute and
/// return a freshly pre-signed URL via `task.copyWith(url: ...)`.
final class const S3SubTaskMeta({
  /// The S3 multipart phase for this sub-task.
  required final S3SubTaskPhase phase,

  /// The S3 `UploadId` (present for [S3SubTaskPhase.uploadPart] and
  /// [S3SubTaskPhase.complete]).
  final String? uploadId,

  /// 1-based part number (present for [S3SubTaskPhase.uploadPart]).
  final int? partNumber,

  /// Inclusive start byte offset in the source file.
  final int? startByte,

  /// Inclusive end byte offset in the source file.
  final int? endByte,

  /// Total source file size in bytes.
  final int? totalBytes,

  /// 1-based attempt number for this sub-task (`1` on first run, `> 1` on retries).
  final int attempt = 1,
}) {
  /// Serializes this metadata to JSON string for [Task.metaData].
  String toJsonString() => jsonEncode({
    'protocol': s3Protocol,
    'phase': phase.name,
    'uploadId': ?uploadId,
    'partNumber': ?partNumber,
    'startByte': ?startByte,
    'endByte': ?endByte,
    'totalBytes': ?totalBytes,
    'attempt': attempt,
  });

  /// Parses [S3SubTaskMeta] from a sub-task's [Task.metaData], returning `null`
  /// if [metaData] is not S3 sub-task metadata.
  static S3SubTaskMeta? tryParse(String metaData) {
    if (metaData.isEmpty) {
      return null;
    }
    try {
      final decoded = jsonDecode(metaData);
      if (decoded is! Map || decoded['protocol'] != s3Protocol) {
        return null;
      }
      final phaseName = decoded['phase'] as String?;
      final phase = S3SubTaskPhase.values
          .where((p) => p.name == phaseName)
          .firstOrNull;
      if (phase == null) {
        return null;
      }
      return S3SubTaskMeta(
        phase: phase,
        uploadId: decoded['uploadId'] as String?,
        partNumber: (decoded['partNumber'] as num?)?.toInt(),
        startByte: (decoded['startByte'] as num?)?.toInt(),
        endByte: (decoded['endByte'] as num?)?.toInt(),
        totalBytes: (decoded['totalBytes'] as num?)?.toInt(),
        attempt: (decoded['attempt'] as num?)?.toInt() ?? 1,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Top-level entrypoint factory for [S3MultipartLogicalTaskHandler].
///
/// Annotated with `@pragma('vm:entry-point')` so Android/iOS headless background
/// engines can instantiate [S3MultipartLogicalTaskHandler] after app kill.
@pragma('vm:entry-point')
LogicalTaskHandler s3LogicalTaskHandlerFactory() =>
    S3MultipartLogicalTaskHandler();

/// Convenience helper to register [S3MultipartLogicalTaskHandler] with
/// [FileDownloader].
Future<bool> registerS3LogicalTaskHandler({bool registerPlugins = false}) =>
    FileDownloader().registerLogicalTaskHandler(
      protocol: s3Protocol,
      factory: s3LogicalTaskHandlerFactory,
      registerPlugins: registerPlugins,
    );

/// Convenience wrapper for constructing a [LogicalTask] targeting the
/// `s3_multipart` protocol for AWS S3 and S3-compatible stores (R2, MinIO,
/// GCS XML Interop, Spaces, B2).
extension type const S3MultipartUploadTask(LogicalTask task)
    implements LogicalTask {
  /// Creates an S3 multipart upload [LogicalTask].
  ///
  /// Supports both:
  /// - **Full 3-phase flow** (`POST ?uploads` -> concurrent `PUT` parts ->
  ///   `POST ?uploadId=...`), using [url] (or explicit [initiateUrl],
  ///   [partUrls], [completeUrl]), and
  /// - **Pre-initiated / backend-coordinated flow**, by supplying [uploadId]
  ///   (and optionally [partUrls], [completeUrl], or `completeUpload: false`
  ///   which returns the JSON list of `{partNumber, eTag}` in `responseBody`
  ///   on completion).
  ///
  /// Attach a `@pragma('vm:entry-point')` `TaskOptions(onTaskStart: ...)` hook
  /// (inspecting `S3SubTaskMeta.tryParse(task.metaData)`) to mint or re-sign
  /// expired pre-signed URLs before each sub-task or retry runs.
  S3MultipartUploadTask.create({
    required String url,
    required String filename,
    String? taskId,
    Map<String, String>? headers,
    String directory = '',
    BaseDirectory baseDirectory = BaseDirectory.applicationDocuments,
    String group = FileDownloader.defaultGroup,
    Updates updates = Updates.statusAndProgress,
    bool requiresWiFi = false,
    int retries = 2,
    String metaData = '',
    String displayName = '',
    bool allowPause = true,
    int priority = 5,
    TaskOptions? options,
    TaskNotificationConfig? notificationConfig,
    Duration? stallTimeout,
    String? uploadId,
    String? initiateUrl,
    List<String>? partUrls,
    String? completeUrl,
    bool completeUpload = true,
    int partSize = 5 * 1024 * 1024,
    int maxConcurrentParts = 4,
    int subTaskRetries = 2,
    String contentType = 'application/octet-stream',
  }) : task = LogicalTask(
         protocol: s3Protocol,
         url: url,
         taskId: taskId,
         filename: filename,
         headers: headers,
         directory: directory,
         baseDirectory: baseDirectory,
         group: group,
         updates: updates,
         requiresWiFi: requiresWiFi,
         retries: retries,
         metaData: metaData,
         displayName: displayName,
         allowPause: allowPause,
         priority: priority,
         options: options,
         notificationConfig: notificationConfig,
         stallTimeout: stallTimeout,
         protocolData: {
           'uploadId': ?uploadId,
           'initiateUrl': ?initiateUrl,
           'partUrls': ?partUrls,
           'completeUrl': ?completeUrl,
           'completeUpload': completeUpload,
           'partSize': partSize < 1 ? 1 : partSize,
           'maxConcurrentParts': maxConcurrentParts.clamp(1, 16),
           'subTaskRetries': subTaskRetries < 0 ? 0 : subTaskRetries,
           'contentType': contentType,
         },
       );
}

/// Pure-Dart [LogicalTaskHandler] implementing S3 Multipart Uploads with a
/// sliding concurrency window, `ETag` collection, XML completion, and
/// `onTaskStart`/`Auth` pre-signed URL hook forwarding.
final class S3MultipartLogicalTaskHandler extends LogicalTaskHandler {
  static const _phaseInitiate = 'initiate';
  static const _phaseParts = 'parts';
  static const _phaseComplete = 'complete';
  static const _phasePaused = 'paused';
  static const _partsWeightBudget = 0.94;

  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final task = context.task;
    if (!isValidHttpUrl(task.url)) {
      return LogicalTaskResponse.fail(
        task,
        TaskUrlException('Invalid S3 object URL: "${task.url}"'),
      );
    }

    final fileSize = await resolveUploadFileSize(context);
    if (fileSize == null) {
      return LogicalTaskResponse.fail(
        task,
        TaskFileSystemException(
          'File to upload does not exist: ${context.filePath(task)}',
        ),
      );
    }
    if (fileSize == 0) {
      return LogicalTaskResponse.fail(
        task,
        TaskException('S3 multipart upload requires a non-empty file'),
      );
    }

    final partSize =
        ((task.protocolData['partSize'] as num?)?.toInt() ?? 5 * 1024 * 1024)
            .clamp(1, fileSize);
    final partCount = (fileSize + partSize - 1) ~/ partSize;
    final partUrls = (task.protocolData['partUrls'] as List?)?.cast<String>();
    if (partUrls != null && partUrls.length < partCount) {
      return LogicalTaskResponse.fail(
        task,
        TaskException(
          'Insufficient S3 partUrls: need $partCount, got ${partUrls.length}',
        ),
      );
    }

    final uploadId = task.protocolData['uploadId'] as String?;
    final completeUpload = task.protocolData['completeUpload'] as bool? ?? true;

    context.state
      ..['fileSize'] = fileSize
      ..['partSize'] = partSize
      ..['partCount'] = partCount
      ..['completedParts'] = <String, String>{}
      ..['inFlight'] = <String, int>{}
      ..['partRetries'] = <String, int>{};
    if (uploadId != null && uploadId.isNotEmpty) {
      context.state['uploadId'] = uploadId;
    }

    final skipInitiate =
        (uploadId != null && uploadId.isNotEmpty) ||
        (partUrls != null && !completeUpload);
    if (skipInitiate) {
      context.state['phase'] = _phaseParts;
      final toEnqueue = _fillSlidingWindow(context);
      return LogicalTaskResponse(
        tasksToEnqueue: toEnqueue,
        status: TaskStatus.running,
      );
    }

    return _enqueueInitiate(context, status: TaskStatus.running);
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async {
    final phase = context.state['phase'] as String?;
    return switch (update.status) {
      .complete => switch (phase) {
        _phaseInitiate => _handleInitiateComplete(context, update),
        _phaseParts => _handlePartComplete(context, update),
        _phaseComplete => _handleCompleteFinished(context, update),
        _ => LogicalTaskResponse.fail(
          context.task,
          TaskException('Unexpected S3 multipart phase "$phase"'),
        ),
      },
      .failed => switch (phase) {
        _phaseParts => _handlePartFailed(context, update),
        _ => _failFromSubTask(context, update),
      },
      .notFound || .canceled => _failFromSubTask(context, update),
      .paused ||
      .enqueued ||
      .running ||
      .waitingToRetry => const LogicalTaskResponse(),
    };
  }

  @override
  Future<LogicalTaskResponse> onPause(LogicalTaskContext context) async {
    context.state
      ..['phase'] = _phasePaused
      ..['inFlight'] = <String, int>{};
    return const LogicalTaskResponse(
      cancelAllSubTasks: true,
      status: TaskStatus.paused,
    );
  }

  @override
  Future<LogicalTaskResponse> onResume(LogicalTaskContext context) async {
    final uploadId = context.state['uploadId'] as String?;
    final partUrls = (context.task.protocolData['partUrls'] as List?)
        ?.cast<String>();
    final completeUpload =
        context.task.protocolData['completeUpload'] as bool? ?? true;

    if ((uploadId == null || uploadId.isEmpty) &&
        !(partUrls != null && !completeUpload)) {
      return _enqueueInitiate(context, status: TaskStatus.running);
    }

    final partCount = (context.state['partCount'] as num).toInt();
    final completed = _readCompletedParts(context);
    if (completed.length >= partCount) {
      if (!completeUpload) {
        return _completeWithoutFinalizeCall(context, completed);
      }
      return _enqueueComplete(context, completed, status: TaskStatus.running);
    }

    context.state
      ..['phase'] = _phaseParts
      ..['inFlight'] = <String, int>{};
    final toEnqueue = _fillSlidingWindow(context);
    return LogicalTaskResponse(
      tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onCancel(LogicalTaskContext context) async =>
      const LogicalTaskResponse(
        cancelAllSubTasks: true,
        status: TaskStatus.canceled,
      );

  LogicalTaskResponse _enqueueInitiate(
    LogicalTaskContext context, {
    TaskStatus? status,
  }) {
    final parent = context.task;
    final fileSize = (context.state['fileSize'] as num).toInt();
    final explicitUrl = parent.protocolData['initiateUrl'] as String?;
    final initiateUrl = (explicitUrl != null && explicitUrl.isNotEmpty)
        ? explicitUrl
        : _appendQuery(parent.url, 'uploads');
    final contentType =
        parent.protocolData['contentType'] as String? ??
        'application/octet-stream';
    final nonce = nextSubTaskNonce(context);

    final initTask = DataTask(
      taskId: '${parent.taskId}__s3_init_$nonce',
      url: initiateUrl,
      httpRequestMethod: 'POST',
      post: '',
      contentType: contentType,
      headers: parent.headers,
      group: '${parent.group}.s3_sub',
      updates: Updates.status,
      requiresWiFi: parent.requiresWiFi,
      retries: _subTaskRetries(parent),
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: S3SubTaskMeta(
        phase: .initiate,
        totalBytes: fileSize,
      ).toJsonString(),
    );

    context.state['phase'] = _phaseInitiate;
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(initTask, progressWeight: 0.02)],
      status: status,
    );
  }

  LogicalTaskResponse _handleInitiateComplete(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final uploadId = parseS3UploadIdFromXml(update.responseBody ?? '');
    if (uploadId == null) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('S3 InitiateMultipartUpload response missing UploadId'),
      );
    }

    context.state
      ..['uploadId'] = uploadId
      ..['phase'] = _phaseParts
      ..['inFlight'] = <String, int>{};

    final toEnqueue = _fillSlidingWindow(context);
    return LogicalTaskResponse(tasksToEnqueue: toEnqueue);
  }

  LogicalTaskResponse _handlePartComplete(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final inFlight = _readInFlight(context);
    final partNumber = inFlight.remove(update.task.taskId);
    context.state['inFlight'] = inFlight;

    if (partNumber == null) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('Unknown S3 part sub-task ${update.task.taskId}'),
      );
    }

    final etag = headerIgnoreCase(update.responseHeaders, 'etag')?.trim();
    if (etag == null || etag.isEmpty) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('S3 UploadPart $partNumber response missing ETag header'),
      );
    }

    final completed = _readCompletedParts(context);
    completed[partNumber] = etag;
    _writeCompletedParts(context, completed);

    final partCount = (context.state['partCount'] as num).toInt();
    if (completed.length >= partCount) {
      final completeUpload =
          context.task.protocolData['completeUpload'] as bool? ?? true;
      if (!completeUpload) {
        return _completeWithoutFinalizeCall(context, completed);
      }
      return _enqueueComplete(context, completed);
    }

    final toEnqueue = _fillSlidingWindow(context);
    return LogicalTaskResponse(
      tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
    );
  }

  LogicalTaskResponse _handlePartFailed(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final inFlight = _readInFlight(context);
    final partNumber = inFlight.remove(update.task.taskId);
    context.state['inFlight'] = inFlight;

    if (partNumber == null) {
      return _failFromSubTask(context, update);
    }

    final partRetries = _readPartRetries(context);
    final retriesUsed = partRetries[partNumber] ?? 0;
    if (retriesUsed >= _subTaskRetries(context.task)) {
      return _failFromSubTask(context, update);
    }

    final nextRetry = retriesUsed + 1;
    partRetries[partNumber] = nextRetry;
    _writePartRetries(context, partRetries);

    final baseDelayMillis =
        (context.task.protocolData['retryBaseDelayMillis'] as num?)?.toInt();
    final retryRequest = _buildPartRequest(
      context,
      partNumber,
      attempt: nextRetry + 1,
      delay: retryBackoffDelay(nextRetry, baseDelayMillis: baseDelayMillis),
    );
    inFlight[retryRequest.task.taskId] = partNumber;
    context.state['inFlight'] = inFlight;
    return LogicalTaskResponse(tasksToEnqueue: [retryRequest]);
  }

  LogicalTaskResponse _enqueueComplete(
    LogicalTaskContext context,
    Map<int, String> completedParts, {
    TaskStatus? status,
  }) {
    final parent = context.task;
    final uploadId = context.state['uploadId'] as String?;
    final fileSize = (context.state['fileSize'] as num).toInt();
    final explicitUrl = parent.protocolData['completeUrl'] as String?;
    final String completeUrl;
    if (explicitUrl != null && explicitUrl.isNotEmpty) {
      completeUrl = explicitUrl;
    } else if (uploadId != null && uploadId.isNotEmpty) {
      completeUrl = _appendQuery(
        parent.url,
        'uploadId=${Uri.encodeQueryComponent(uploadId)}',
      );
    } else {
      return LogicalTaskResponse.fail(
        parent,
        TaskException('Missing uploadId or completeUrl for S3 completion'),
      );
    }

    final xmlBody = buildS3CompleteMultipartXml(completedParts);
    final nonce = nextSubTaskNonce(context);

    final completeTask = DataTask(
      taskId: '${parent.taskId}__s3_complete_$nonce',
      url: completeUrl,
      httpRequestMethod: 'POST',
      post: xmlBody,
      contentType: 'application/xml',
      headers: parent.headers,
      group: '${parent.group}.s3_sub',
      updates: Updates.status,
      requiresWiFi: parent.requiresWiFi,
      retries: _subTaskRetries(parent),
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: S3SubTaskMeta(
        phase: .complete,
        uploadId: uploadId,
        totalBytes: fileSize,
      ).toJsonString(),
    );

    context.state['phase'] = _phaseComplete;
    return LogicalTaskResponse(
      tasksToEnqueue: [
        LogicalSubTaskRequest(completeTask, progressWeight: 0.02),
      ],
      status: status,
    );
  }

  LogicalTaskResponse _handleCompleteFinished(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) => LogicalTaskResponse(
    progress: 1.0,
    statusUpdate: TaskStatusUpdate(
      context.task,
      TaskStatus.complete,
      null,
      update.responseBody,
      update.responseHeaders,
      update.responseStatusCode,
      update.mimeType,
      update.charSet,
    ),
  );

  LogicalTaskResponse _completeWithoutFinalizeCall(
    LogicalTaskContext context,
    Map<int, String> completedParts,
  ) {
    final sortedParts = completedParts.keys.toList()..sort();
    final summary = jsonEncode({
      'uploadId': context.state['uploadId'],
      'parts': [
        for (final partNumber in sortedParts)
          {'partNumber': partNumber, 'eTag': completedParts[partNumber]},
      ],
    });
    return LogicalTaskResponse(
      progress: 1.0,
      statusUpdate: TaskStatusUpdate(
        context.task,
        TaskStatus.complete,
        null,
        summary,
      ),
    );
  }

  List<LogicalSubTaskRequest> _fillSlidingWindow(LogicalTaskContext context) {
    final parent = context.task;
    final partCount = (context.state['partCount'] as num).toInt();
    final limit =
        ((parent.protocolData['maxConcurrentParts'] as num?)?.toInt() ?? 4)
            .clamp(1, 16);

    final inFlight = _readInFlight(context);
    final inFlightParts = inFlight.values.toSet();
    final completed = _readCompletedParts(context);
    final partRetries = _readPartRetries(context);
    final requests = <LogicalSubTaskRequest>[];

    for (var partNumber = 1; partNumber <= partCount; partNumber++) {
      if (inFlight.length >= limit) {
        break;
      }
      if (completed.containsKey(partNumber) ||
          inFlightParts.contains(partNumber)) {
        continue;
      }

      final request = _buildPartRequest(
        context,
        partNumber,
        attempt: (partRetries[partNumber] ?? 0) + 1,
      );
      inFlight[request.task.taskId] = partNumber;
      inFlightParts.add(partNumber);
      requests.add(request);
    }

    context.state['inFlight'] = inFlight;
    return requests;
  }

  LogicalSubTaskRequest _buildPartRequest(
    LogicalTaskContext context,
    int partNumber, {
    required int attempt,
    Duration? delay,
  }) {
    final parent = context.task;
    final fileSize = (context.state['fileSize'] as num).toInt();
    final partSize = (context.state['partSize'] as num).toInt();
    final uploadId = context.state['uploadId'] as String?;
    final partUrls = (parent.protocolData['partUrls'] as List?)?.cast<String>();
    final contentType =
        parent.protocolData['contentType'] as String? ??
        'application/octet-stream';

    final startByte = (partNumber - 1) * partSize;
    final endExclusive = (startByte + partSize) > fileSize
        ? fileSize
        : startByte + partSize;
    final endByte = endExclusive - 1;
    final partBytes = endExclusive - startByte;

    final partUrl = partUrls != null
        ? partUrls[partNumber - 1]
        : _appendQuery(
            parent.url,
            'partNumber=$partNumber&uploadId=${Uri.encodeQueryComponent(uploadId ?? '')}',
          );
    final nonce = nextSubTaskNonce(context);

    final partTask = UploadTask(
      taskId: '${parent.taskId}__s3_part_${partNumber}_$nonce',
      url: partUrl,
      filename: parent.filename,
      directory: parent.directory,
      baseDirectory: parent.baseDirectory,
      httpRequestMethod: 'PUT',
      post: 'binary',
      mimeType: contentType,
      headers: {
        ...parent.headers,
        'Range': 'bytes=$startByte-$endByte',
        'Content-Disposition': '',
      },
      group: '${parent.group}.s3_sub',
      updates: Updates.statusAndProgress,
      requiresWiFi: parent.requiresWiFi,
      // Keep retries=0 so retries get a fresh taskId and re-invoke onTaskStart/Auth.
      retries: 0,
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: S3SubTaskMeta(
        phase: .uploadPart,
        uploadId: uploadId,
        partNumber: partNumber,
        startByte: startByte,
        endByte: endByte,
        totalBytes: fileSize,
        attempt: attempt,
      ).toJsonString(),
    );

    return LogicalSubTaskRequest(
      partTask,
      progressWeight: (partBytes / fileSize) * _partsWeightBudget,
      delay: delay,
    );
  }

  LogicalTaskResponse _failFromSubTask(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final message = switch (update.exception) {
      final TaskException ex => ex.description,
      null =>
        'S3 sub-task ${update.task.taskId} ended with ${update.status.name}',
    };
    return LogicalTaskResponse.fail(
      context.task,
      update.exception ?? TaskException(message),
    );
  }

  String _appendQuery(String url, String querySegment) =>
      url.contains('?') ? '$url&$querySegment' : '$url?$querySegment';

  int _subTaskRetries(LogicalTask parent) =>
      ((parent.protocolData['subTaskRetries'] as num?)?.toInt() ?? 2).clamp(
        0,
        10,
      );

  Map<String, int> _readInFlight(LogicalTaskContext context) {
    final raw = context.state['inFlight'] as Map? ?? const {};
    return {
      for (final entry in raw.entries)
        entry.key.toString(): (entry.value as num).toInt(),
    };
  }

  Map<int, String> _readCompletedParts(LogicalTaskContext context) {
    final raw = context.state['completedParts'] as Map? ?? const {};
    return {
      for (final entry in raw.entries)
        int.parse(entry.key.toString()): entry.value.toString(),
    };
  }

  void _writeCompletedParts(
    LogicalTaskContext context,
    Map<int, String> parts,
  ) {
    context.state['completedParts'] = {
      for (final entry in parts.entries) '${entry.key}': entry.value,
    };
  }

  Map<int, int> _readPartRetries(LogicalTaskContext context) {
    final raw = context.state['partRetries'] as Map? ?? const {};
    return {
      for (final entry in raw.entries)
        int.parse(entry.key.toString()): (entry.value as num).toInt(),
    };
  }

  void _writePartRetries(LogicalTaskContext context, Map<int, int> retries) {
    context.state['partRetries'] = {
      for (final entry in retries.entries) '${entry.key}': entry.value,
    };
  }
}
