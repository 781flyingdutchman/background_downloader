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

/// Protocol identifier for Google Cloud Storage resumable upload
/// [LogicalTask]s.
const gcsProtocol = 'gcs_resumable';

/// Top-level entrypoint factory for [GcsLogicalTaskHandler].
///
/// Annotated with `@pragma('vm:entry-point')` so Android/iOS headless background
/// engines can instantiate [GcsLogicalTaskHandler] after app kill.
@pragma('vm:entry-point')
LogicalTaskHandler gcsLogicalTaskHandlerFactory() => GcsLogicalTaskHandler();

/// Convenience helper to register [GcsLogicalTaskHandler] with
/// [FileDownloader].
Future<bool> registerGcsLogicalTaskHandler({bool registerPlugins = false}) =>
    FileDownloader().registerLogicalTaskHandler(
      protocol: gcsProtocol,
      factory: gcsLogicalTaskHandlerFactory,
      registerPlugins: registerPlugins,
    );

/// Convenience wrapper for constructing a [LogicalTask] targeting the
/// `gcs_resumable` protocol for Google Cloud Storage (and compatible APIs).
extension type const GcsUploadTask(LogicalTask task) implements LogicalTask {
  /// Creates a Google Cloud Storage resumable upload [LogicalTask].
  ///
  /// When [isSessionUri] is `false` (default), [url] is the GCS resumable
  /// upload initiation endpoint (`POST` with `X-Upload-Content-Type`,
  /// `X-Upload-Content-Length`, and optional JSON [objectMetadata]), which
  /// returns the resumable session URI in the `Location` response header.
  ///
  /// When [isSessionUri] is `true`, [url] is an already-initiated GCS
  /// resumable session URI (for example, minted by your backend) and chunks
  /// are uploaded directly via `PUT` without a `POST` initiation step.
  ///
  /// Note: Against live Google Cloud Storage, intermediate [chunkSize] values
  /// must be a multiple of 256 KiB (`262144` bytes); the default is 5 MiB.
  GcsUploadTask.create({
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
    bool isSessionUri = false,
    String contentType = 'application/octet-stream',
    Map<String, dynamic>? objectMetadata,
    int chunkSize = 5 * 1024 * 1024,
    int subTaskRetries = 2,
  }) : task = LogicalTask(
         protocol: gcsProtocol,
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
           'isSessionUri': isSessionUri,
           'contentType': contentType,
           'objectMetadata': ?objectMetadata,
           'chunkSize': chunkSize < 1 ? 1 : chunkSize,
           'subTaskRetries': subTaskRetries < 0 ? 0 : subTaskRetries,
         },
       );
}

/// Pure-Dart [LogicalTaskHandler] implementing Google Cloud Storage resumable
/// uploads (`POST ?uploadType=resumable` -> chunked `PUT` handling `308 Resume
/// Incomplete` + `Range` header -> `200`/`201` completion).
final class GcsLogicalTaskHandler extends LogicalTaskHandler {
  static const _phaseInitiate = 'initiate';
  static const _phaseChunk = 'chunk';
  static const _phaseZeroByte = 'zeroByte';
  static const _phasePaused = 'paused';
  static const _uploadWeightBudget = 0.96;

  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final task = context.task;
    if (!isValidHttpUrl(task.url)) {
      return LogicalTaskResponse.fail(
        task,
        TaskUrlException('Invalid GCS upload URL: "${task.url}"'),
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

    final isSessionUri = task.protocolData['isSessionUri'] as bool? ?? false;
    context.state
      ..['fileSize'] = fileSize
      ..['offset'] = 0
      ..['retryCount'] = 0;

    if (isSessionUri) {
      context.state['sessionUri'] = task.url;
      if (fileSize == 0) {
        return _enqueueZeroBytePut(context, status: TaskStatus.running);
      }
      return _enqueueNextChunk(context, status: TaskStatus.running);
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
        _phaseChunk || _phaseZeroByte => _completeResponse(context, update),
        _ => LogicalTaskResponse.fail(
          context.task,
          TaskException('Unexpected GCS resumable phase "$phase"'),
        ),
      },
      .failed => switch (phase) {
        _phaseChunk => _handleChunkFailed(context, update),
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
    context.state['phase'] = _phasePaused;
    return const LogicalTaskResponse(
      cancelAllSubTasks: true,
      status: TaskStatus.paused,
    );
  }

  @override
  Future<LogicalTaskResponse> onResume(LogicalTaskContext context) async {
    final sessionUri = context.state['sessionUri'] as String?;
    if (sessionUri == null || sessionUri.isEmpty) {
      return _enqueueInitiate(context, status: TaskStatus.running);
    }
    final fileSize = (context.state['fileSize'] as num).toInt();
    if (fileSize == 0) {
      return _enqueueZeroBytePut(context, status: TaskStatus.running);
    }
    return _enqueueNextChunk(context, status: TaskStatus.running);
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
    final contentType =
        parent.protocolData['contentType'] as String? ??
        'application/octet-stream';
    final objectMetadata = parent.protocolData['objectMetadata'] as Map?;
    final body = objectMetadata != null ? jsonEncode(objectMetadata) : '';
    final postContentType = objectMetadata != null
        ? 'application/json; charset=UTF-8'
        : contentType;
    final nonce = nextSubTaskNonce(context);

    final initTask = DataTask(
      taskId: '${parent.taskId}__gcs_init_$nonce',
      url: parent.url,
      httpRequestMethod: 'POST',
      post: body,
      contentType: postContentType,
      headers: {
        ...parent.headers,
        'X-Upload-Content-Type': contentType,
        'X-Upload-Content-Length': '$fileSize',
      },
      group: '${parent.group}.gcs_sub',
      updates: Updates.status,
      requiresWiFi: parent.requiresWiFi,
      retries: _subTaskRetries(parent),
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: jsonEncode({'protocol': gcsProtocol, 'phase': _phaseInitiate}),
    );

    context.state['phase'] = _phaseInitiate;
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(initTask)],
      status: status,
    );
  }

  LogicalTaskResponse _handleInitiateComplete(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final location = headerIgnoreCase(update.responseHeaders, 'location');
    if (location == null || location.trim().isEmpty) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('GCS initiation response missing Location header'),
      );
    }

    final sessionUri = resolveRelativeUrl(context.task.url, location);
    context.state['sessionUri'] = sessionUri;

    final fileSize = (context.state['fileSize'] as num).toInt();
    if (fileSize == 0) {
      return _enqueueZeroBytePut(context);
    }
    return _enqueueNextChunk(context);
  }

  LogicalTaskResponse _enqueueZeroBytePut(
    LogicalTaskContext context, {
    TaskStatus? status,
  }) {
    final parent = context.task;
    final sessionUri = context.state['sessionUri'] as String;
    final contentType =
        parent.protocolData['contentType'] as String? ??
        'application/octet-stream';
    final nonce = nextSubTaskNonce(context);

    final zeroPutTask = DataTask(
      taskId: '${parent.taskId}__gcs_zero_$nonce',
      url: sessionUri,
      httpRequestMethod: 'PUT',
      post: '',
      contentType: contentType,
      headers: {...parent.headers, 'Content-Range': 'bytes */0'},
      group: '${parent.group}.gcs_sub',
      updates: Updates.status,
      requiresWiFi: parent.requiresWiFi,
      retries: _subTaskRetries(parent),
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: jsonEncode({
        'protocol': gcsProtocol,
        'phase': _phaseZeroByte,
        'sessionUri': sessionUri,
      }),
    );

    context.state['phase'] = _phaseZeroByte;
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(zeroPutTask)],
      status: status,
    );
  }

  LogicalTaskResponse _handleChunkFailed(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    if (update.exception case final TaskHttpException httpEx) {
      final code = httpEx.httpResponseCode;
      if (code == 308) {
        final fileSize = (context.state['fileSize'] as num).toInt();
        final expectedEnd = (context.state['expectedEnd'] as num).toInt();
        final rangeEnd = parseByteRangeEnd(
          headerIgnoreCase(update.responseHeaders, 'range'),
        );
        final nextOffset = rangeEnd != null ? rangeEnd + 1 : expectedEnd + 1;

        context.state
          ..['retryCount'] = 0
          ..['offset'] = nextOffset;

        if (nextOffset >= fileSize) {
          return LogicalTaskResponse.fail(
            context.task,
            TaskException(
              'GCS returned 308 Resume Incomplete at end of file ($nextOffset/$fileSize)',
            ),
          );
        }
        return _enqueueNextChunk(context);
      }

      if (code == 410) {
        return _failFromSubTask(context, update);
      }
    }

    final retryCount = (context.state['retryCount'] as num?)?.toInt() ?? 0;
    final maxRetries = _subTaskRetries(context.task);
    if (retryCount >= maxRetries) {
      return _failFromSubTask(context, update);
    }

    final nextAttempt = retryCount + 1;
    context.state['retryCount'] = nextAttempt;
    final baseDelayMillis =
        (context.task.protocolData['retryBaseDelayMillis'] as num?)?.toInt();
    return _enqueueNextChunk(
      context,
      delay: retryBackoffDelay(nextAttempt, baseDelayMillis: baseDelayMillis),
    );
  }

  LogicalTaskResponse _enqueueNextChunk(
    LogicalTaskContext context, {
    TaskStatus? status,
    Duration? delay,
  }) {
    final parent = context.task;
    final sessionUri = context.state['sessionUri'] as String;
    final fileSize = (context.state['fileSize'] as num).toInt();
    final offset = (context.state['offset'] as num).toInt();
    final contentType =
        parent.protocolData['contentType'] as String? ??
        'application/octet-stream';
    final chunkSize =
        ((parent.protocolData['chunkSize'] as num?)?.toInt() ?? 5 * 1024 * 1024)
            .clamp(1, fileSize);
    final endExclusive = (offset + chunkSize) > fileSize
        ? fileSize
        : offset + chunkSize;
    final endInclusive = endExclusive - 1;
    final chunkLength = endExclusive - offset;
    final nonce = nextSubTaskNonce(context);

    final chunkTask = UploadTask(
      taskId: '${parent.taskId}__gcs_chunk_$nonce',
      url: sessionUri,
      filename: parent.filename,
      directory: parent.directory,
      baseDirectory: parent.baseDirectory,
      httpRequestMethod: 'PUT',
      post: 'binary',
      mimeType: contentType,
      headers: {
        ...parent.headers,
        'Content-Range': 'bytes $offset-$endInclusive/$fileSize',
        'Range': 'bytes=$offset-$endInclusive',
        'Content-Disposition': '',
      },
      group: '${parent.group}.gcs_sub',
      updates: Updates.statusAndProgress,
      requiresWiFi: parent.requiresWiFi,
      // Keep retries=0 so 308 Resume Incomplete reaches Dart without native retries.
      retries: 0,
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: jsonEncode({
        'protocol': gcsProtocol,
        'phase': _phaseChunk,
        'sessionUri': sessionUri,
        'offset': offset,
        'end': endInclusive,
        'totalBytes': fileSize,
      }),
    );

    context.state
      ..['phase'] = _phaseChunk
      ..['expectedEnd'] = endInclusive;

    final progressBase = ((offset / fileSize) * _uploadWeightBudget).clamp(
      0.0,
      0.999,
    );
    final weight = (chunkLength / fileSize) * _uploadWeightBudget;

    return LogicalTaskResponse(
      progress: progressBase,
      tasksToEnqueue: [
        LogicalSubTaskRequest(chunkTask, progressWeight: weight, delay: delay),
      ],
      status: status,
    );
  }

  LogicalTaskResponse _completeResponse(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final sessionUri = context.state['sessionUri'] as String?;
    final headers = <String, String>{
      ...?update.responseHeaders,
      if (sessionUri != null &&
          headerIgnoreCase(update.responseHeaders, 'location') == null)
        'location': sessionUri,
    };
    return LogicalTaskResponse(
      progress: 1.0,
      statusUpdate: TaskStatusUpdate(
        context.task,
        TaskStatus.complete,
        null,
        update.responseBody,
        headers,
        update.responseStatusCode,
        update.mimeType,
        update.charSet,
      ),
    );
  }

  LogicalTaskResponse _failFromSubTask(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final message = switch (update.exception) {
      final TaskException ex => ex.description,
      null =>
        'GCS sub-task ${update.task.taskId} ended with ${update.status.name}',
    };
    return LogicalTaskResponse.fail(
      context.task,
      update.exception ?? TaskException(message),
    );
  }

  int _subTaskRetries(LogicalTask parent) =>
      ((parent.protocolData['subTaskRetries'] as num?)?.toInt() ?? 2).clamp(
        0,
        10,
      );
}
