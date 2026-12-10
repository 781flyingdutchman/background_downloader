import 'dart:ui';

import '../exceptions.dart';
import '../file_downloader.dart';
import '../logical_task/logical_task_context.dart';
import '../logical_task/logical_task_handler.dart';
import '../logical_task/logical_task_models.dart';
import '../models.dart';
import '../options/task_options.dart';
import '../task.dart';

/// Protocol identifier for Dart callback [LogicalTask]s.
const callbackProtocol = 'callback';

/// Signature for a function executed by a [CallbackTask].
///
/// Must be a top-level or static function annotated with
/// `@pragma('vm:entry-point')` so Android/iOS background engines can resolve it
/// when the app is suspended or killed.
///
/// Return values control task completion:
/// - Returning `null` completes the task with [TaskStatus.complete].
/// - Returning a final [TaskStatusUpdate] (`complete`, `notFound`, `failed`, or
///   `canceled`) finalizes the task with that update (allowing you to return a
///   custom `responseBody`, `responseHeaders`, `responseStatusCode`,
///   `exception`, etc.).
/// - Returning a non-final [TaskStatusUpdate] fails the task with a descriptive
///   [TaskException].
/// - Throwing any error or exception fails the task with [TaskStatus.failed].
typedef CallbackTaskFunction = Future<TaskStatusUpdate?> Function(
  LogicalTaskContext context,
);

/// Top-level entrypoint factory for [CallbackLogicalTaskHandler].
///
/// Annotated with `@pragma('vm:entry-point')` so Android/iOS headless background
/// engines can instantiate [CallbackLogicalTaskHandler] after app kill.
@pragma('vm:entry-point')
LogicalTaskHandler callbackLogicalTaskHandlerFactory() =>
    CallbackLogicalTaskHandler();

/// Convenience helper to register [CallbackLogicalTaskHandler] with
/// [FileDownloader].
///
/// Pass `registerPlugins: true` if your [CallbackTaskFunction] uses Flutter
/// plugins (such as `shared_preferences` or `flutter_local_notifications`) when
/// executed in a background isolate.
Future<bool> registerCallbackLogicalTaskHandler({
  bool registerPlugins = false,
}) => FileDownloader().registerLogicalTaskHandler(
  protocol: callbackProtocol,
  factory: callbackLogicalTaskHandlerFactory,
  registerPlugins: registerPlugins,
);

/// Convenience wrapper for constructing a [LogicalTask] targeting the
/// `callback` protocol.
extension type const CallbackTask(LogicalTask task) implements LogicalTask {
  /// Extracts the optional JSON-encodable [data] map passed to
  /// [CallbackTask.create] from [context], or an empty map if omitted.
  static Map<String, dynamic> dataOf(LogicalTaskContext context) {
    final raw = context.task.protocolData['data'];
    return switch (raw) {
      final Map map => Map<String, dynamic>.from(map),
      _ => const {},
    };
  }

  /// Creates a [CallbackTask] that invokes [callback] immediately, at/after
  /// [earliestStartTime], and/or after [startAfterTaskIds] finish satisfying
  /// [startAfterRequires] (all must be `complete`, any must match for
  /// `failed`/`notFound`/`canceled` after all finish, or any final state if
  /// `null`).
  ///
  /// [callback] must be a top-level or static function annotated with
  /// `@pragma('vm:entry-point')`.
  ///
  /// Optional [data] must be JSON-encodable and is accessible inside [callback]
  /// via [CallbackTask.dataOf(context)].
  ///
  /// If [earliestStartTime], [startAfterTaskIds], or [startAfterRequires] are
  /// provided alongside [options], they are merged via `options.copyWith(...)`.
  factory CallbackTask.create({
    required CallbackTaskFunction callback,
    DateTime? earliestStartTime,
    List<String>? startAfterTaskIds,
    TaskStatus? startAfterRequires,
    Map<String, dynamic>? data,
    String url = '',
    String? taskId,
    String? filename,
    String directory = '',
    BaseDirectory baseDirectory = BaseDirectory.applicationDocuments,
    String group = FileDownloader.defaultGroup,
    Updates updates = Updates.status,
    bool requiresWiFi = false,
    String metaData = '',
    String displayName = '',
    int priority = 5,
    TaskOptions? options,
    TaskNotificationConfig? notificationConfig,
  }) {
    final rawHandle = PluginUtilities.getCallbackHandle(callback)
        ?.toRawHandle();
    assert(
      rawHandle != null,
      'CallbackTask callback must be a top-level or static function, '
      'and marked with @pragma("vm:entry-point")',
    );
    if (rawHandle == null) {
      throw ArgumentError(
        'CallbackTask callback must be a top-level or static function '
        'marked with @pragma("vm:entry-point")',
      );
    }
    final hasOverrides =
        earliestStartTime != null ||
        startAfterTaskIds != null ||
        startAfterRequires != null;
    final resolvedOptions = hasOverrides
        ? (options ?? TaskOptions()).copyWith(
            earliestStartTime: earliestStartTime,
            startAfterTaskIds: startAfterTaskIds,
            startAfterRequires: startAfterRequires,
          )
        : options;
    return CallbackTask(
      LogicalTask(
        protocol: callbackProtocol,
        url: url,
        taskId: taskId,
        filename: filename,
        directory: directory,
        baseDirectory: baseDirectory,
        group: group,
        updates: updates,
        requiresWiFi: requiresWiFi,
        metaData: metaData,
        displayName: displayName,
        allowPause: false,
        priority: priority,
        options: resolvedOptions,
        notificationConfig: notificationConfig,
        protocolData: {'callbackRawHandle': rawHandle, 'data': ?data},
      ),
    );
  }

  /// Optional JSON-encodable [data] map passed to [CallbackTask.create].
  Map<String, dynamic> get data {
    final raw = task.protocolData['data'];
    return switch (raw) {
      final Map map => Map<String, dynamic>.from(map),
      _ => const {},
    };
  }
}

/// Pure-Dart [LogicalTaskHandler] that executes a registered
/// [CallbackTaskFunction] on [onStart] and finalizes the parent [LogicalTask].
final class CallbackLogicalTaskHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final rawHandle = (context.task.protocolData['callbackRawHandle'] as num?)
        ?.toInt();
    if (rawHandle == null) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException(
          'Missing callbackRawHandle for CallbackTask ${context.task.taskId}',
        ),
      );
    }
    final callback = PluginUtilities.getCallbackFromHandle(
      CallbackHandle.fromRawHandle(rawHandle),
    );
    if (callback is! CallbackTaskFunction) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException(
          'Could not resolve callback for CallbackTask ${context.task.taskId}',
        ),
      );
    }
    final result = await callback(context);
    return switch (result) {
      null => LogicalTaskResponse.complete(context.task),
      final update when update.status.isFinalState => LogicalTaskResponse(
        statusUpdate: update,
      ),
      final update => LogicalTaskResponse.fail(
        context.task,
        TaskException(
          'CallbackTask returned non-final status ${update.status}',
        ),
      ),
    };
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async => const LogicalTaskResponse();
}
