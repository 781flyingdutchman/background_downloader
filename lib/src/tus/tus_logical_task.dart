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

/// Protocol identifier for TUS (`1.0.0`) resumable upload [LogicalTask]s.
const tusProtocol = 'tus';

/// Default TUS protocol version header value (`Tus-Resumable`).
const defaultTusVersion = '1.0.0';

/// Top-level entrypoint factory for [TusLogicalTaskHandler].
///
/// Annotated with `@pragma('vm:entry-point')` so Android/iOS headless background
/// engines can instantiate [TusLogicalTaskHandler] after app kill.
@pragma('vm:entry-point')
LogicalTaskHandler tusLogicalTaskHandlerFactory() => TusLogicalTaskHandler();

/// Convenience helper to register [TusLogicalTaskHandler] with
/// [FileDownloader].
Future<bool> registerTusLogicalTaskHandler({bool registerPlugins = false}) =>
    FileDownloader().registerLogicalTaskHandler(
      protocol: tusProtocol,
      factory: tusLogicalTaskHandlerFactory,
      registerPlugins: registerPlugins,
    );

/// Convenience wrapper for constructing a [LogicalTask] targeting the
/// `tus` resumable upload protocol (`1.0.0`).
extension type const TusUploadTask(LogicalTask task) implements LogicalTask {
  /// Creates a TUS resumable upload [LogicalTask].
  ///
  /// When [createUpload] is `true` (default), [url] is the TUS creation
  /// endpoint (`POST` with `Upload-Length` and optional `Upload-Metadata`),
  /// which returns the upload resource URL in the `Location` header.
  ///
  /// When [createUpload] is `false`, [url] must already point to an existing
  /// TUS upload resource; the handler starts with a `HEAD` request to query the
  /// server's `Upload-Offset` and resumes uploading from that byte.
  TusUploadTask.create({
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
    bool createUpload = true,
    int chunkSize = 5 * 1024 * 1024,
    Map<String, String> uploadMetadata = const {},
    int subTaskRetries = 2,
    String tusVersion = defaultTusVersion,
  }) : task = LogicalTask(
         protocol: tusProtocol,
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
           'createUpload': createUpload,
           'chunkSize': chunkSize < 1 ? 1 : chunkSize,
           if (uploadMetadata.isNotEmpty) 'uploadMetadata': uploadMetadata,
           'subTaskRetries': subTaskRetries < 0 ? 0 : subTaskRetries,
           'tusVersion': tusVersion,
         },
       );
}

/// Pure-Dart [LogicalTaskHandler] implementing the core TUS `1.0.0` resumable
/// upload flow (`POST` creation -> chunked `PATCH` uploads -> `HEAD` offset
/// recovery on pause/resume or mid-chunk failure).
final class TusLogicalTaskHandler extends LogicalTaskHandler {
  static const _phaseCreate = 'create';
  static const _phaseHead = 'head';
  static const _phasePatch = 'patch';
  static const _phasePaused = 'paused';
  static const _uploadWeightBudget = 0.96;

  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final task = context.task;
    if (!isValidHttpUrl(task.url)) {
      return LogicalTaskResponse.fail(
        task,
        TaskUrlException('Invalid TUS upload URL: "${task.url}"'),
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

    final rawMetadata = task.protocolData['uploadMetadata'] as Map?;
    final String encodedMetadata;
    try {
      encodedMetadata = rawMetadata == null
          ? ''
          : encodeTusMetadata({
              for (final entry in rawMetadata.entries)
                entry.key.toString(): entry.value.toString(),
            });
    } on ArgumentError catch (e) {
      return LogicalTaskResponse.fail(
        task,
        TaskException('Invalid TUS uploadMetadata: ${e.message}'),
      );
    }

    final createUpload = task.protocolData['createUpload'] as bool? ?? true;
    final tusVersion =
        task.protocolData['tusVersion'] as String? ?? defaultTusVersion;

    context.state
      ..['fileSize'] = fileSize
      ..['offset'] = 0
      ..['retryCount'] = 0
      ..['tusVersion'] = tusVersion
      ..['uploadMetadataHeader'] = encodedMetadata;

    if (!createUpload) {
      context.state['uploadUrl'] = task.url;
      return _enqueueHead(context, status: TaskStatus.running);
    }

    return _enqueueCreate(context, status: TaskStatus.running);
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async {
    final phase = context.state['phase'] as String?;
    return switch (update.status) {
      .complete => switch (phase) {
        _phaseCreate => _handleCreateComplete(context, update),
        _phaseHead => _handleHeadComplete(context, update),
        _phasePatch => _handlePatchComplete(context, update),
        _ => LogicalTaskResponse.fail(
          context.task,
          TaskException('Unexpected TUS phase "$phase"'),
        ),
      },
      .failed => switch (phase) {
        _phasePatch => _handlePatchFailed(context, update),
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
    final uploadUrl = context.state['uploadUrl'] as String?;
    if (uploadUrl == null || uploadUrl.isEmpty) {
      return _enqueueCreate(context, status: TaskStatus.running);
    }
    return _enqueueHead(context, status: TaskStatus.running);
  }

  @override
  Future<LogicalTaskResponse> onCancel(LogicalTaskContext context) async =>
      const LogicalTaskResponse(
        cancelAllSubTasks: true,
        status: TaskStatus.canceled,
      );

  LogicalTaskResponse _enqueueCreate(
    LogicalTaskContext context, {
    TaskStatus? status,
  }) {
    final parent = context.task;
    final fileSize = (context.state['fileSize'] as num).toInt();
    final tusVersion =
        context.state['tusVersion'] as String? ?? defaultTusVersion;
    final encodedMeta = context.state['uploadMetadataHeader'] as String? ?? '';
    final subTaskRetries = _subTaskRetries(parent);
    final nonce = nextSubTaskNonce(context);

    final createTask = DataTask(
      taskId: '${parent.taskId}__tus_create_$nonce',
      url: parent.url,
      httpRequestMethod: 'POST',
      post: '',
      headers: {
        ...parent.headers,
        'Tus-Resumable': tusVersion,
        'Upload-Length': '$fileSize',
        if (encodedMeta.isNotEmpty) 'Upload-Metadata': encodedMeta,
      },
      group: '${parent.group}.tus_sub',
      updates: Updates.status,
      requiresWiFi: parent.requiresWiFi,
      retries: subTaskRetries,
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: jsonEncode({'protocol': tusProtocol, 'phase': _phaseCreate}),
    );

    context.state['phase'] = _phaseCreate;
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(createTask)],
      status: status,
    );
  }

  LogicalTaskResponse _enqueueHead(
    LogicalTaskContext context, {
    TaskStatus? status,
    Duration? delay,
  }) {
    final parent = context.task;
    final uploadUrl = context.state['uploadUrl'] as String;
    final tusVersion =
        context.state['tusVersion'] as String? ?? defaultTusVersion;
    final subTaskRetries = _subTaskRetries(parent);
    final nonce = nextSubTaskNonce(context);

    final headTask = DataTask(
      taskId: '${parent.taskId}__tus_head_$nonce',
      url: uploadUrl,
      httpRequestMethod: 'HEAD',
      headers: {...parent.headers, 'Tus-Resumable': tusVersion},
      group: '${parent.group}.tus_sub',
      updates: Updates.status,
      requiresWiFi: parent.requiresWiFi,
      retries: subTaskRetries,
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: jsonEncode({
        'protocol': tusProtocol,
        'phase': _phaseHead,
        'uploadUrl': uploadUrl,
      }),
    );

    context.state['phase'] = _phaseHead;
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(headTask, delay: delay)],
      status: status,
    );
  }

  LogicalTaskResponse _handleCreateComplete(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final location = headerIgnoreCase(update.responseHeaders, 'location');
    if (location == null || location.trim().isEmpty) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('TUS creation response missing Location header'),
      );
    }

    final uploadUrl = resolveRelativeUrl(context.task.url, location);
    context.state['uploadUrl'] = uploadUrl;

    final fileSize = (context.state['fileSize'] as num).toInt();
    if (fileSize == 0) {
      return _completeResponse(context.task, update, uploadUrl);
    }

    return _enqueueNextPatch(context);
  }

  LogicalTaskResponse _handleHeadComplete(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final uploadUrl = context.state['uploadUrl'] as String;
    final offsetHeader = headerIgnoreCase(
      update.responseHeaders,
      'upload-offset',
    );
    final serverOffset = int.tryParse(offsetHeader?.trim() ?? '');
    if (serverOffset == null || serverOffset < 0) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('TUS HEAD response missing valid Upload-Offset header'),
      );
    }

    context.state['offset'] = serverOffset;
    final fileSize = (context.state['fileSize'] as num).toInt();
    if (serverOffset >= fileSize) {
      return _completeResponse(context.task, update, uploadUrl);
    }

    return _enqueueNextPatch(context);
  }

  LogicalTaskResponse _handlePatchComplete(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final uploadUrl = context.state['uploadUrl'] as String;
    final fileSize = (context.state['fileSize'] as num).toInt();
    final expectedEndOffset = (context.state['expectedEndOffset'] as num)
        .toInt();
    final offsetHeader = headerIgnoreCase(
      update.responseHeaders,
      'upload-offset',
    );
    final newOffset =
        int.tryParse(offsetHeader?.trim() ?? '') ?? expectedEndOffset;

    context.state
      ..['retryCount'] = 0
      ..['offset'] = newOffset;

    if (newOffset >= fileSize) {
      return _completeResponse(context.task, update, uploadUrl);
    }
    return _enqueueNextPatch(context);
  }

  LogicalTaskResponse _handlePatchFailed(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    if (update.exception case final TaskHttpException httpEx
        when httpEx.httpResponseCode == 410) {
      return _failFromSubTask(context, update);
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
    return _enqueueHead(
      context,
      delay: retryBackoffDelay(nextAttempt, baseDelayMillis: baseDelayMillis),
    );
  }

  LogicalTaskResponse _enqueueNextPatch(LogicalTaskContext context) {
    final parent = context.task;
    final uploadUrl = context.state['uploadUrl'] as String;
    final fileSize = (context.state['fileSize'] as num).toInt();
    final offset = (context.state['offset'] as num).toInt();
    final chunkSize =
        ((parent.protocolData['chunkSize'] as num?)?.toInt() ?? 5 * 1024 * 1024)
            .clamp(1, fileSize);
    final endExclusive = (offset + chunkSize) > fileSize
        ? fileSize
        : offset + chunkSize;
    final endInclusive = endExclusive - 1;
    final chunkLength = endExclusive - offset;
    final tusVersion =
        context.state['tusVersion'] as String? ?? defaultTusVersion;
    final nonce = nextSubTaskNonce(context);

    final patchTask = UploadTask(
      taskId: '${parent.taskId}__tus_patch_$nonce',
      url: uploadUrl,
      filename: parent.filename,
      directory: parent.directory,
      baseDirectory: parent.baseDirectory,
      httpRequestMethod: 'PATCH',
      post: 'binary',
      mimeType: 'application/offset+octet-stream',
      headers: {
        ...parent.headers,
        'Tus-Resumable': tusVersion,
        'Upload-Offset': '$offset',
        'Range': 'bytes=$offset-$endInclusive',
        'Content-Disposition': '',
      },
      group: '${parent.group}.tus_sub',
      updates: Updates.statusAndProgress,
      requiresWiFi: parent.requiresWiFi,
      // Keep retries=0 so failures probe authoritative server Upload-Offset via HEAD.
      retries: 0,
      priority: parent.priority,
      options: subTaskOptionsFor(parent.options),
      metaData: jsonEncode({
        'protocol': tusProtocol,
        'phase': _phasePatch,
        'uploadUrl': uploadUrl,
        'offset': offset,
        'chunkLength': chunkLength,
      }),
    );

    context.state
      ..['phase'] = _phasePatch
      ..['expectedEndOffset'] = endExclusive;

    final progressBase = ((offset / fileSize) * _uploadWeightBudget).clamp(
      0.0,
      0.999,
    );
    final weight = (chunkLength / fileSize) * _uploadWeightBudget;

    return LogicalTaskResponse(
      progress: progressBase,
      tasksToEnqueue: [
        LogicalSubTaskRequest(patchTask, progressWeight: weight),
      ],
    );
  }

  LogicalTaskResponse _completeResponse(
    LogicalTask parent,
    TaskStatusUpdate lastUpdate,
    String uploadUrl,
  ) {
    final headers = <String, String>{
      ...?lastUpdate.responseHeaders,
      if (headerIgnoreCase(lastUpdate.responseHeaders, 'location') == null)
        'location': uploadUrl,
    };
    return LogicalTaskResponse(
      progress: 1.0,
      statusUpdate: TaskStatusUpdate(
        parent,
        TaskStatus.complete,
        null,
        lastUpdate.responseBody,
        headers,
        lastUpdate.responseStatusCode,
        lastUpdate.mimeType,
        lastUpdate.charSet,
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
        'TUS sub-task ${update.task.taskId} ended with ${update.status.name}',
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
