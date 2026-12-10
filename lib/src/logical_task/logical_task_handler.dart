import 'dart:ui';

import 'package:logging/logging.dart';

import '../exceptions.dart';
import '../models.dart';
import '../task.dart';
import 'logical_task_context.dart';
import 'logical_task_models.dart';

final _log = Logger('LogicalTaskHandler');

/// Base class for pure-Dart protocol extensions orchestrated by [LogicalTask].
///
/// Register an instance factory with [FileDownloader.registerLogicalTaskHandler].
/// Each lifecycle method receives a [LogicalTaskContext] and returns a
/// [LogicalTaskResponse] instructing the native/desktop engine what sub-task
/// or parent status/progress actions to perform next.
///
/// Implementations may run in a headless Dart isolate when the app is suspended
/// or killed, so handlers should avoid relying on UI state and should use
/// [LogicalTaskContext.state], [LogicalTaskContext.workingDirectory], and
/// [LogicalTaskContext.filePath] instead of app singletons or plugins (unless
/// `registerPlugins: true` was passed during registration).
abstract class LogicalTaskHandler {
  /// Called when a [LogicalTask] for this protocol begins executing,
  /// immediately after [TaskStatus.running] has been emitted (which may occur
  /// after [TaskOptions.earliestStartTime] or after [TaskStatus.enqueued]).
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context);

  /// Called when a child sub-task reaches a final state (`complete`,
  /// `failed`, `canceled`, `notFound`) or `paused`.
  ///
  /// When a sub-task has `retriesRemaining > 0` and fails, the native/desktop
  /// engine automatically retries it with exponential backoff and only calls
  /// this method once retries are exhausted.
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  );

  /// Called when a child sub-task produces [ResumeData] (for example, when
  /// paused or after a resumable failure).
  Future<LogicalTaskResponse> onSubTaskResumeData(
    LogicalTaskContext context,
    ResumeData resumeData,
  ) async => const LogicalTaskResponse();

  /// Called when the user pauses the parent [LogicalTask].
  ///
  /// Default implementation pauses all active sub-tasks and marks the parent
  /// task [TaskStatus.paused].
  Future<LogicalTaskResponse> onPause(LogicalTaskContext context) async =>
      const LogicalTaskResponse(
        pauseAllSubTasks: true,
        status: TaskStatus.paused,
      );

  /// Called when the user resumes a paused [LogicalTask].
  ///
  /// Default implementation resumes all paused sub-tasks and marks the parent
  /// task [TaskStatus.running].
  Future<LogicalTaskResponse> onResume(LogicalTaskContext context) async =>
      const LogicalTaskResponse(
        resumeAllSubTasks: true,
        status: TaskStatus.running,
      );

  /// Called when the user cancels the parent [LogicalTask] (or `reset` cancels
  /// its group).
  ///
  /// Default implementation cancels all active sub-tasks and marks the parent
  /// task [TaskStatus.canceled].
  Future<LogicalTaskResponse> onCancel(LogicalTaskContext context) async =>
      const LogicalTaskResponse(
        cancelAllSubTasks: true,
        status: TaskStatus.canceled,
      );
}

/// Dispatches [event] to a [LogicalTaskHandler] resolved from
/// [event.handlerRawHandle] (or [handlerOverride] on Desktop / in tests).
///
/// Uncaught exceptions thrown by the handler are caught and converted into a
/// failing [LogicalTaskResponse] that cancels active sub-tasks so the parent
/// [LogicalTask] never stalls in a non-final state.
Future<LogicalTaskResponse> dispatchLogicalTaskEvent(
  LogicalTaskEvent event, {
  LogicalTaskHandler? handlerOverride,
}) async {
  try {
    final handler = handlerOverride ?? _resolveHandler(event);
    final baseDirs = <BaseDirectory, String>{
      for (final entry in event.baseDirectories.entries)
        BaseDirectory.values[int.parse(entry.key)]: entry.value,
    };
    final context = LogicalTaskContext(
      task: event.logicalTask,
      state: event.state,
      activeSubTaskIds: event.activeSubTaskIds,
      workingDirectoryRelativePath: event.workingDirectoryRelativePath,
      baseDirectories: baseDirs,
    );
    if (!await context.workingDirectory.exists()) {
      await context.workingDirectory.create(recursive: true);
    }
    final response = await switch (event.eventType) {
      .start => handler.onStart(context),
      .pause => handler.onPause(context),
      .resume => handler.onResume(context),
      .cancel => handler.onCancel(context),
      .subTaskStatusUpdate => () {
        final update = event.subTaskStatusUpdate;
        if (update == null) {
          throw StateError(
            'LogicalTaskEvent.subTaskStatusUpdate missing for subTaskStatusUpdate event',
          );
        }
        return handler.onSubTaskStatusUpdate(context, update);
      }(),
      .subTaskResumeData => () {
        final resumeData = event.subTaskResumeData;
        if (resumeData == null) {
          throw StateError(
            'LogicalTaskEvent.subTaskResumeData missing for subTaskResumeData event',
          );
        }
        return handler.onSubTaskResumeData(context, resumeData);
      }(),
    };
    if (response.tasksToEnqueue?.any((req) => req.task is LogicalTask) ==
        true) {
      throw ArgumentError('Nested LogicalTasks are not supported');
    }
    return response.withUpdatedState(context.state);
  } catch (e, stackTrace) {
    _log.warning(
      'Unhandled error in LogicalTaskHandler for protocol "${event.protocol}" '
      '(taskId: ${event.logicalTask.taskId}): $e\n$stackTrace',
    );
    return LogicalTaskResponse.fail(
      event.logicalTask,
      TaskException('LogicalTaskHandler error: $e'),
    );
  }
}

LogicalTaskHandler _resolveHandler(LogicalTaskEvent event) {
  final rawHandle = event.handlerRawHandle;
  if (rawHandle == null) {
    throw StateError(
      'Missing handlerRawHandle for LogicalTask protocol "${event.protocol}"',
    );
  }
  final callback = PluginUtilities.getCallbackFromHandle(
    CallbackHandle.fromRawHandle(rawHandle),
  );
  if (callback is! LogicalTaskHandlerFactory) {
    throw StateError(
      'Could not resolve LogicalTaskHandlerFactory for protocol "${event.protocol}" '
      'from handle $rawHandle',
    );
  }
  return callback();
}
