import 'dart:ui';

import '../models.dart';
import '../task.dart';
import 'auth.dart';
import 'retry_config.dart';

typedef BeforeTaskStartCallback = Future<TaskStatusUpdate?> Function(Task task);

typedef OnTaskStartCallback = Future<Task?> Function(Task original);

typedef OnTaskFinishedCallback = Future<void> Function(
  TaskStatusUpdate taskStatusUpdate,
);

/// Internal options attached to a sub-task spawned by a [LogicalTask]
final class const SubTaskOptions(
  final String parentTaskId, [
  final double? progressWeight,
]) {
  /// Create object from JSON
  SubTaskOptions.fromJson(Map<String, dynamic> json)
    : this(
        json['parentTaskId'] as String,
        (json['progressWeight'] as num?)?.toDouble(),
      );

  /// Creates JSON map of this object
  Map<String, dynamic> toJson() => {
    'parentTaskId': parentTaskId,
    if (progressWeight != null) 'progressWeight': progressWeight,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SubTaskOptions &&
          runtimeType == other.runtimeType &&
          parentTaskId == other.parentTaskId &&
          progressWeight == other.progressWeight;

  @override
  int get hashCode => Object.hash(parentTaskId, progressWeight);

  @override
  String toString() =>
      'SubTaskOptions{parentTaskId: $parentTaskId, progressWeight: $progressWeight}';
}

/// Holds various options related to the task that are not included in the
/// task's properties, as they are rare
class TaskOptions {
  final int? _beforeTaskStartRawHandle;
  final int? _onTaskStartRawHandle;
  final int? _onTaskFinishedRawHandle;

  /// The [Auth] object associated with this task
  final Auth? auth;

  /// Internal options for sub-tasks belonging to a [LogicalTask]
  final SubTaskOptions? subTaskOptions;

  /// Optional earliest UTC date/time at or after which the task should start
  /// executing (best-effort "not before" scheduling).
  ///
  /// When set to a time in the future, the task remains in [TaskStatus.enqueued]
  /// until at or after [earliestStartTime]:
  /// - **iOS**: uses `URLSessionTask.earliestBeginDate` (and a lightweight
  ///   sentinel `URLSessionDownloadTask` for [LogicalTask]). Requires network
  ///   reachability to wake and must complete within the session's
  ///   `resourceTimeout` (default 4 hours). Pre-start sentinel errors fail the
  ///   task.
  /// - **Android**: uses a `WorkManager` `OneTimeWorkRequest` with an initial
  ///   delay (subject to OS Doze/battery optimization).
  /// - **Desktop**: uses an in-process Dart `Timer`, so it only executes while
  ///   the app process remains running.
  ///
  /// Not supported for [ParallelDownloadTask] (tasks with `chunks > 1` ignore
  /// [earliestStartTime] and start immediately). If [earliestStartTime] is in
  /// the past at enqueue time, the task starts immediately.
  final DateTime? earliestStartTime;

  /// Optional list of `taskId`s that must finish before this task starts
  /// executing.
  ///
  /// Matching semantics for [startAfterRequires]:
  /// - `null` (default): **all** listed prerequisites must reach any final
  ///   state before this task starts.
  /// - [TaskStatus.complete]: **all** listed prerequisites must finish with
  ///   [TaskStatus.complete]. If any prerequisite ends otherwise, the dependent
  ///   task is discarded / emits [TaskStatus.canceled].
  /// - [TaskStatus.failed], [TaskStatus.notFound], or [TaskStatus.canceled]:
  ///   waits until **all** listed prerequisites reach a final state, and then
  ///   starts if **any** prerequisite ended with [startAfterRequires] (otherwise
  ///   discards / emits [TaskStatus.canceled]).
  ///
  /// While waiting on prerequisites, the task remains in [TaskStatus.enqueued].
  ///
  /// Additional behavior:
  /// - **Recent completions (10-second window)**: If a prerequisite already
  ///   finished within the last 10 seconds before enqueue, its recorded final
  ///   status is used immediately. If a prerequisite is neither active nor in
  ///   the 10-second recent-completions cache (or all prerequisites have already
  ///   finished without satisfying [startAfterRequires]), `enqueue` rejects the
  ///   dependent task and returns `false`.
  /// - **Stale purge**: Dependent tasks waiting for longer than 24 hours are
  ///   periodically purged (every 100 store accesses) and emit
  ///   [TaskStatus.canceled].
  /// - **Composes with [earliestStartTime]**: If both are set, the task waits
  ///   until prerequisites finish with [startAfterRequires] satisfied and then
  ///   defers until [earliestStartTime] if still in the future.
  final List<String>? startAfterTaskIds;

  /// Optional final [TaskStatus] condition applied across [startAfterTaskIds]
  /// before this task may start.
  ///
  /// Must be a final state (`complete`, `failed`, `notFound`, or `canceled`),
  /// or `null` to accept any final state:
  /// - `complete`: all tasks in [startAfterTaskIds] must finish with `complete`.
  /// - `failed` / `notFound` / `canceled`: waits for all tasks in
  ///   [startAfterTaskIds] to finish, then runs if any finished with that status.
  /// - `null`: all tasks in [startAfterTaskIds] must reach any final state.
  final TaskStatus? startAfterRequires;

  /// Optional per-task retry configuration for progress-aware retry refills
  /// and configurable backoff delays.
  final RetryConfig? retryConfig;

  /// Constructor for [TaskOptions], containing "native" callbacks:
  ///
  /// * `beforeTaskStart`: a callback called before a task starts executing.
  ///    The callback receives the `Task` and returns `null` if the task should
  ///    continue, or a `TaskStatusUpdate` if it should not start - in which
  ///    case the `TaskStatusUpdate` is posted as the last state update for the task
  /// * `onTaskStart`: a callback called before a task starts executing.
  ///    The callback receives the `Task` and returns `null` if it did not
  ///    change anything, or a modified `Task` if it needs to use a different
  ///    url or header. It is called after `onAuth` for token refresh, if that is set
  /// * `onTaskFinished`: a callback called when the task has finished.
  ///    The callback receives the final `TaskStatusUpdate`.
  /// * `auth`: an [Auth] object that facilitates management of authorization
  ///    tokens and refresh tokens, and includes an `onAuth` callback similar to
  ///    `onTaskStart`
  /// * `earliestStartTime`: optional earliest date/time at or after which the
  ///    task should begin executing
  /// * `startAfterTaskIds`: optional list of prerequisite `taskId`s that must
  ///    all finish before this task starts
  /// * `startAfterRequires`: optional final [TaskStatus] condition for
  ///    `startAfterTaskIds` (all must be `complete` if `complete`, any match once
  ///    all finish for `failed`/`notFound`/`canceled`, or any final state if
  ///    `null`)
  TaskOptions({
    BeforeTaskStartCallback? beforeTaskStart,
    OnTaskStartCallback? onTaskStart,
    OnTaskFinishedCallback? onTaskFinished,
    this.auth,
    this.subTaskOptions,
    DateTime? earliestStartTime,
    List<String>? startAfterTaskIds,
    this.startAfterRequires,
    this.retryConfig,
  }) : earliestStartTime = earliestStartTime?.toUtc(),
       startAfterTaskIds = _normalizeStartAfterTaskIds(startAfterTaskIds),
       _beforeTaskStartRawHandle = beforeTaskStart != null
           ? PluginUtilities.getCallbackHandle(beforeTaskStart)?.toRawHandle()
           : null,
       _onTaskStartRawHandle = onTaskStart != null
           ? PluginUtilities.getCallbackHandle(onTaskStart)?.toRawHandle()
           : null,
       _onTaskFinishedRawHandle = onTaskFinished != null
           ? PluginUtilities.getCallbackHandle(onTaskFinished)?.toRawHandle()
           : null {
    assert(
      beforeTaskStart == null || _beforeTaskStartRawHandle != null,
      _notTopLevel('beforeTaskStart'),
    );
    assert(
      onTaskStart == null || _onTaskStartRawHandle != null,
      _notTopLevel('onTaskStart'),
    );
    assert(
      onTaskFinished == null || _onTaskFinishedRawHandle != null,
      _notTopLevel('onTaskFinished'),
    );
    if (startAfterRequires != null && !startAfterRequires!.isFinalState) {
      throw ArgumentError.value(
        startAfterRequires,
        'startAfterRequires',
        'startAfterRequires must be a final TaskStatus (complete, failed, notFound, or canceled)',
      );
    }
  }

  static List<String>? _normalizeStartAfterTaskIds(List<String>? ids) {
    if (ids == null || ids.isEmpty) {
      return null;
    }
    final deduped = <String>{};
    for (final id in ids) {
      if (id.isNotEmpty) {
        deduped.add(id);
      }
    }
    return deduped.isEmpty ? null : List<String>.unmodifiable(deduped);
  }

  TaskOptions._raw(
    this._beforeTaskStartRawHandle,
    this._onTaskStartRawHandle,
    this._onTaskFinishedRawHandle, {
    required this.auth,
    required this.subTaskOptions,
    required this.earliestStartTime,
    required this.startAfterTaskIds,
    required this.startAfterRequires,
    required this.retryConfig,
  });

  static String _notTopLevel(String callbackName) =>
      '$callbackName callback must be a top level or static function, '
      'and marked with @pragma("vm:entry-point")';

  /// Create the object from JSON
  TaskOptions.fromJson(Map<String, dynamic> json)
    : _beforeTaskStartRawHandle = json['beforeTaskStartRawHandle'] as int?,
      _onTaskStartRawHandle = json['onTaskStartRawHandle'] as int?,
      _onTaskFinishedRawHandle = json['onTaskFinishedRawHandle'] as int?,
      auth = json['auth'] != null ? Auth.fromJson(json['auth']) : null,
      subTaskOptions = json['subTaskOptions'] != null
          ? SubTaskOptions.fromJson(
              Map<String, dynamic>.from(json['subTaskOptions'] as Map),
            )
          : null,
      earliestStartTime = json['earliestStartTime'] != null
          ? DateTime.fromMillisecondsSinceEpoch(
              (json['earliestStartTime'] as num).toInt(),
              isUtc: true,
            )
          : null,
      startAfterTaskIds = _normalizeStartAfterTaskIds(
        (json['startAfterTaskIds'] as List?)?.cast<String>(),
      ),
      startAfterRequires = json['startAfterRequires'] != null
          ? TaskStatus.values[(json['startAfterRequires'] as num).toInt()]
          : null,
      retryConfig = json['retryConfig'] != null
          ? RetryConfig.fromJson(
              Map<String, dynamic>.from(json['retryConfig'] as Map),
            )
          : null;

  /// Returns a copy of this [TaskOptions] with optional overrides
  TaskOptions copyWith({
    Auth? auth,
    SubTaskOptions? subTaskOptions,
    bool clearSubTaskOptions = false,
    DateTime? earliestStartTime,
    bool clearEarliestStartTime = false,
    List<String>? startAfterTaskIds,
    bool clearStartAfterTaskIds = false,
    TaskStatus? startAfterRequires,
    bool clearStartAfterRequires = false,
    RetryConfig? retryConfig,
    bool clearRetryConfig = false,
  }) {
    final resolvedRequires = clearStartAfterRequires
        ? null
        : (startAfterRequires ?? this.startAfterRequires);
    if (resolvedRequires != null && !resolvedRequires.isFinalState) {
      throw ArgumentError.value(
        resolvedRequires,
        'startAfterRequires',
        'startAfterRequires must be a final TaskStatus (complete, failed, notFound, or canceled)',
      );
    }
    return TaskOptions._raw(
      _beforeTaskStartRawHandle,
      _onTaskStartRawHandle,
      _onTaskFinishedRawHandle,
      auth: auth ?? this.auth,
      subTaskOptions: clearSubTaskOptions
          ? null
          : (subTaskOptions ?? this.subTaskOptions),
      earliestStartTime: clearEarliestStartTime
          ? null
          : (earliestStartTime?.toUtc() ?? this.earliestStartTime),
      startAfterTaskIds: clearStartAfterTaskIds
          ? null
          : (_normalizeStartAfterTaskIds(startAfterTaskIds) ??
                this.startAfterTaskIds),
      startAfterRequires: resolvedRequires,
      retryConfig: clearRetryConfig ? null : (retryConfig ?? this.retryConfig),
    );
  }

  /// Returns the [BeforeTaskStartCallback] registered with this [TaskOptions], or null
  BeforeTaskStartCallback? get beforeTaskStartCallBack =>
      _beforeTaskStartRawHandle != null
      ? PluginUtilities.getCallbackFromHandle(
          CallbackHandle.fromRawHandle(_beforeTaskStartRawHandle),
        ) as BeforeTaskStartCallback?
      : null;

  /// Returns the [OnTaskStartCallback] registered with this [TaskOptions], or null
  OnTaskStartCallback? get onTaskStartCallBack => _onTaskStartRawHandle != null
      ? PluginUtilities.getCallbackFromHandle(
          CallbackHandle.fromRawHandle(_onTaskStartRawHandle),
        ) as OnTaskStartCallback?
      : null;

  /// Returns the [OnTaskFinishedCallback] registered with this [TaskOptions], or null
  OnTaskFinishedCallback? get onTaskFinishedCallBack =>
      _onTaskFinishedRawHandle != null
      ? PluginUtilities.getCallbackFromHandle(
          CallbackHandle.fromRawHandle(_onTaskFinishedRawHandle),
        ) as OnTaskFinishedCallback?
      : null;

  /// True if [TaskOptions] contains any callback
  bool get hasCallback =>
      _beforeTaskStartRawHandle != null ||
      _onTaskStartRawHandle != null ||
      _onTaskFinishedRawHandle != null ||
      auth?.hasOnAuthCallback == true;

  /// Creates JSON map of this object
  Map<String, dynamic> toJson() => {
    'beforeTaskStartRawHandle': _beforeTaskStartRawHandle,
    'onTaskStartRawHandle': _onTaskStartRawHandle,
    'onTaskFinishedRawHandle': _onTaskFinishedRawHandle,
    'auth': auth?.toJson(),
    if (subTaskOptions != null) 'subTaskOptions': subTaskOptions!.toJson(),
    if (earliestStartTime != null)
      'earliestStartTime': earliestStartTime!.toUtc().millisecondsSinceEpoch,
    'startAfterTaskIds': ?startAfterTaskIds,
    if (startAfterRequires != null)
      'startAfterRequires': startAfterRequires!.index,
    if (retryConfig != null) 'retryConfig': retryConfig!.toJson(),
  };
}
