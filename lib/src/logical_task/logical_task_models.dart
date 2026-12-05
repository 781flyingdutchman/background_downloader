import 'dart:convert';

import '../exceptions.dart';
import '../models.dart';
import '../task.dart';
import 'logical_task_handler.dart';

/// Factory for creating a [LogicalTaskHandler] instance.
///
/// Must be a top-level or static function annotated with
/// `@pragma('vm:entry-point')` so the native callback dispatcher can resolve it
/// when the app runs in a background or killed-app headless isolate.
typedef LogicalTaskHandlerFactory = LogicalTaskHandler Function();

/// The lifecycle event type sent from the platform runner to a
/// [LogicalTaskHandler].
enum LogicalTaskEventType {
  start,
  pause,
  resume,
  cancel,
  subTaskStatusUpdate,
  subTaskResumeData,
}

/// A sub-task enqueue request returned by a [LogicalTaskHandler] inside
/// [LogicalTaskResponse.tasksToEnqueue].
final class const LogicalSubTaskRequest(
  /// The child [Task] to enqueue (must not be a [LogicalTask]).
  final Task task, {

  /// Optional normalized progress weight (`>= 0.0`) contributed by this
  /// sub-task toward the parent [LogicalTask]'s progress.
  ///
  /// When set, the platform aggregates sub-task progress into the parent task
  /// and its system notification in-process without waking Dart.
  final double? progressWeight,

  /// Optional delay before starting (or retrying) this sub-task.
  final Duration? delay,

  /// Optional [ResumeData] to resume a previously paused/partial sub-task.
  final ResumeData? resumeData,
}) {
  this
    : assert(task is! LogicalTask, 'Nested LogicalTasks are not supported'),
      assert(
        progressWeight == null ||
            (progressWeight >= 0 && progressWeight < double.infinity),
        'progressWeight must be a finite number >= 0',
      );

  /// Creates [LogicalSubTaskRequest] from a JSON map.
  factory LogicalSubTaskRequest.fromJson(Map<String, dynamic> json) {
    final task = Task.createFromJson(
      Map<String, dynamic>.from(json['task'] as Map),
    );
    if (task is LogicalTask) {
      throw ArgumentError('Nested LogicalTasks are not supported');
    }
    return LogicalSubTaskRequest(
      task,
      progressWeight: (json['progressWeight'] as num?)?.toDouble(),
      delay: json['delayMillis'] != null
          ? Duration(milliseconds: (json['delayMillis'] as num).toInt())
          : null,
      resumeData: json['resumeData'] != null
          ? ResumeData.fromJson(
              Map<String, dynamic>.from(json['resumeData'] as Map),
            )
          : null,
    );
  }

  /// Serializes this [LogicalSubTaskRequest] to a JSON map.
  Map<String, dynamic> toJson() {
    if (task is LogicalTask) {
      throw ArgumentError('Nested LogicalTasks are not supported');
    }
    if (progressWeight != null && progressWeight! < 0) {
      throw ArgumentError('progressWeight must be >= 0');
    }
    return {
      'task': task.toJson(),
      if (progressWeight != null) 'progressWeight': progressWeight,
      if (delay != null) 'delayMillis': delay!.inMilliseconds,
      if (resumeData != null) 'resumeData': resumeData!.toJson(),
    };
  }
}

/// Wire payload sent from native/desktop to the Dart [LogicalTaskHandler]
/// dispatcher.
final class const LogicalTaskEvent({
  required final String protocol,
  final int? handlerRawHandle,
  required final LogicalTaskEventType eventType,
  required final LogicalTask logicalTask,
  final Map<String, dynamic> state = const {},
  final List<String> activeSubTaskIds = const [],
  required final String workingDirectoryRelativePath,
  final Map<String, String> baseDirectories = const {},
  final TaskStatusUpdate? subTaskStatusUpdate,
  final ResumeData? subTaskResumeData,
}) {
  /// Creates [LogicalTaskEvent] from a JSON map.
  factory LogicalTaskEvent.fromJson(Map<String, dynamic> json) =>
      LogicalTaskEvent(
        protocol: json['protocol'] as String,
        handlerRawHandle: (json['handlerRawHandle'] as num?)?.toInt(),
        eventType:
            LogicalTaskEventType.values[(json['eventType'] as num).toInt()],
        logicalTask: switch (json['logicalTask']) {
          final String raw => LogicalTask.fromJson(
            Map<String, dynamic>.from(jsonDecode(raw) as Map),
          ),
          final Map raw => LogicalTask.fromJson(Map<String, dynamic>.from(raw)),
          _ => throw ArgumentError('Invalid logicalTask in LogicalTaskEvent'),
        },
        state: json['state'] != null
            ? Map<String, dynamic>.from(json['state'] as Map)
            : const {},
        activeSubTaskIds: json['activeSubTaskIds'] != null
            ? List<String>.from(json['activeSubTaskIds'] as List)
            : const [],
        workingDirectoryRelativePath:
            json['workingDirectoryRelativePath'] as String,
        baseDirectories: json['baseDirectories'] != null
            ? Map<String, String>.from(json['baseDirectories'] as Map)
            : const {},
        subTaskStatusUpdate: json['subTaskStatusUpdate'] != null
            ? TaskStatusUpdate.fromJson(
                Map<String, dynamic>.from(json['subTaskStatusUpdate'] as Map),
              )
            : null,
        subTaskResumeData: json['subTaskResumeData'] != null
            ? ResumeData.fromJson(
                Map<String, dynamic>.from(json['subTaskResumeData'] as Map),
              )
            : null,
      );

  /// Serializes this [LogicalTaskEvent] to a JSON map.
  Map<String, dynamic> toJson() => {
    'protocol': protocol,
    if (handlerRawHandle != null) 'handlerRawHandle': handlerRawHandle,
    'eventType': eventType.index,
    'logicalTask': logicalTask.toJson(),
    'state': state,
    'activeSubTaskIds': activeSubTaskIds,
    'workingDirectoryRelativePath': workingDirectoryRelativePath,
    'baseDirectories': baseDirectories,
    if (subTaskStatusUpdate != null)
      'subTaskStatusUpdate': subTaskStatusUpdate!.toJson(),
    if (subTaskResumeData != null)
      'subTaskResumeData': subTaskResumeData!.toJson(),
  };
}

/// Command response returned by a [LogicalTaskHandler] instructing the
/// native/desktop runner what actions to execute next.
final class const LogicalTaskResponse({
  /// New child sub-tasks to enqueue.
  final List<LogicalSubTaskRequest>? tasksToEnqueue,

  /// Specific sub-task IDs to pause.
  final List<String>? taskIdsToPause,

  /// Specific paused sub-task IDs to resume (using saved resume data if present).
  final List<String>? taskIdsToResume,

  /// Specific sub-task IDs to cancel.
  final List<String>? taskIdsToCancel,

  /// If true, pauses all currently active sub-tasks.
  final bool pauseAllSubTasks = false,

  /// If true, resumes paused sub-tasks (using saved resume data if present).
  final bool resumeAllSubTasks = false,

  /// If true, cancels all currently active sub-tasks and pending retries.
  final bool cancelAllSubTasks = false,

  /// Optional simple status change for the parent [LogicalTask].
  ///
  /// Ignored if [statusUpdate] is also provided.
  final TaskStatus? status,

  /// Optional full [TaskStatusUpdate] for the parent [LogicalTask] (carrying
  /// exception, responseBody, responseHeaders, responseStatusCode, etc.).
  final TaskStatusUpdate? statusUpdate,

  /// Optional normalized progress (`0.0`..`1.0`) to emit for the parent
  /// [LogicalTask]. Also updates native's `baseProgress` for weighted tracking.
  final double? progress,

  /// Optional expected total size in bytes when emitting [progress].
  final int? expectedFileSize,

  /// Optional network speed in MB/s when emitting [progress].
  final double? networkSpeed,

  /// Optional estimated time remaining when emitting [progress].
  final Duration? timeRemaining,

  /// Optional override indicating whether the parent [LogicalTask] can
  /// currently be paused/resumed.
  final bool? canResume,

  /// Updated per-task state populated automatically by the dispatcher from
  /// [LogicalTaskContext.state].
  final Map<String, dynamic>? updatedState,

  /// Optional error reported when the handler throws an uncaught exception.
  final TaskException? error,
}) {
  /// Convenience factory for completing the parent [LogicalTask] cleanly.
  factory LogicalTaskResponse.complete(
    LogicalTask task, {
    String? responseBody,
    Map<String, String>? responseHeaders,
    int? responseStatusCode,
    String? mimeType,
    String? charSet,
    bool cancelAllSubTasks = false,
  }) => LogicalTaskResponse(
    cancelAllSubTasks: cancelAllSubTasks,
    statusUpdate: TaskStatusUpdate(
      task,
      TaskStatus.complete,
      null,
      responseBody,
      responseHeaders,
      responseStatusCode,
      mimeType,
      charSet,
    ),
  );

  /// Convenience factory for failing the parent [LogicalTask] cleanly.
  factory LogicalTaskResponse.fail(
    LogicalTask task,
    TaskException exception, {
    bool cancelAllSubTasks = true,
  }) => LogicalTaskResponse(
    cancelAllSubTasks: cancelAllSubTasks,
    statusUpdate: TaskStatusUpdate(task, TaskStatus.failed, exception),
    error: exception,
  );

  /// Creates [LogicalTaskResponse] from a JSON map.
  factory LogicalTaskResponse.fromJson(Map<String, dynamic> json) =>
      LogicalTaskResponse(
        tasksToEnqueue: json['tasksToEnqueue'] != null
            ? (json['tasksToEnqueue'] as List)
                  .map(
                    (e) => LogicalSubTaskRequest.fromJson(
                      Map<String, dynamic>.from(e as Map),
                    ),
                  )
                  .toList(growable: false)
            : null,
        taskIdsToPause: json['taskIdsToPause'] != null
            ? List<String>.from(json['taskIdsToPause'] as List)
            : null,
        taskIdsToResume: json['taskIdsToResume'] != null
            ? List<String>.from(json['taskIdsToResume'] as List)
            : null,
        taskIdsToCancel: json['taskIdsToCancel'] != null
            ? List<String>.from(json['taskIdsToCancel'] as List)
            : null,
        pauseAllSubTasks: json['pauseAllSubTasks'] as bool? ?? false,
        resumeAllSubTasks: json['resumeAllSubTasks'] as bool? ?? false,
        cancelAllSubTasks: json['cancelAllSubTasks'] as bool? ?? false,
        status: json['status'] != null
            ? TaskStatus.values[(json['status'] as num).toInt()]
            : null,
        statusUpdate: json['statusUpdate'] != null
            ? TaskStatusUpdate.fromJson(
                Map<String, dynamic>.from(json['statusUpdate'] as Map),
              )
            : null,
        progress: (json['progress'] as num?)?.toDouble(),
        expectedFileSize: (json['expectedFileSize'] as num?)?.toInt(),
        networkSpeed: (json['networkSpeed'] as num?)?.toDouble(),
        timeRemaining: json['timeRemainingMillis'] != null
            ? Duration(
                milliseconds: (json['timeRemainingMillis'] as num).toInt(),
              )
            : null,
        canResume: json['canResume'] as bool?,
        updatedState: json['updatedState'] != null
            ? Map<String, dynamic>.from(json['updatedState'] as Map)
            : null,
        error: json['error'] != null
            ? TaskException.fromJson(
                Map<String, dynamic>.from(json['error'] as Map),
              )
            : null,
      );

  /// Returns a copy with [updatedState] replaced.
  LogicalTaskResponse withUpdatedState(Map<String, dynamic> state) =>
      LogicalTaskResponse(
        tasksToEnqueue: tasksToEnqueue,
        taskIdsToPause: taskIdsToPause,
        taskIdsToResume: taskIdsToResume,
        taskIdsToCancel: taskIdsToCancel,
        pauseAllSubTasks: pauseAllSubTasks,
        resumeAllSubTasks: resumeAllSubTasks,
        cancelAllSubTasks: cancelAllSubTasks,
        status: status,
        statusUpdate: statusUpdate,
        progress: progress,
        expectedFileSize: expectedFileSize,
        networkSpeed: networkSpeed,
        timeRemaining: timeRemaining,
        canResume: canResume,
        updatedState: state,
        error: error,
      );

  /// Serializes this [LogicalTaskResponse] to a JSON map.
  Map<String, dynamic> toJson() => {
    if (tasksToEnqueue != null)
      'tasksToEnqueue': tasksToEnqueue!
          .map((req) => req.toJson())
          .toList(growable: false),
    if (taskIdsToPause != null) 'taskIdsToPause': taskIdsToPause,
    if (taskIdsToResume != null) 'taskIdsToResume': taskIdsToResume,
    if (taskIdsToCancel != null) 'taskIdsToCancel': taskIdsToCancel,
    if (pauseAllSubTasks) 'pauseAllSubTasks': true,
    if (resumeAllSubTasks) 'resumeAllSubTasks': true,
    if (cancelAllSubTasks) 'cancelAllSubTasks': true,
    if (status != null) 'status': status!.index,
    if (statusUpdate != null) 'statusUpdate': statusUpdate!.toJson(),
    if (progress != null) 'progress': progress,
    if (expectedFileSize != null) 'expectedFileSize': expectedFileSize,
    if (networkSpeed != null) 'networkSpeed': networkSpeed,
    if (timeRemaining != null)
      'timeRemainingMillis': timeRemaining!.inMilliseconds,
    if (canResume != null) 'canResume': canResume,
    if (updatedState != null) 'updatedState': updatedState,
    if (error != null) 'error': error!.toJson(),
  };
}
