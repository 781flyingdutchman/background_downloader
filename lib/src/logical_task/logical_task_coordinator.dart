import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../exceptions.dart';
import '../models.dart';
import '../options/task_options.dart';
import '../task.dart';
import 'logical_task_handler.dart';
import 'logical_task_models.dart';

final _log = Logger('LogicalTaskCoordinator');

/// Pure-Dart state machine and persistence coordinator for [LogicalTask]s.
///
/// Used by [DesktopDownloader] (and directly unit-testable in isolation).
/// Mirrors the exact lifecycle, weighted progress aggregation, per-task serial
/// execution, sub-task auto-retry, and per-task atomic storage semantics of the
/// Android and iOS native `LogicalTaskManager` implementations.
final class LogicalTaskCoordinator {
  static const _logicalTasksSubdir = 'background_downloader/logical_tasks';

  /// Enqueue hook for child sub-tasks
  final Future<bool> Function(Task subTask, {ResumeData? resumeData})
  enqueueSubTask;

  /// Pause hook for child sub-tasks
  final Future<bool> Function(Task subTask) pauseSubTask;

  /// Cancel hook for child sub-tasks
  final Future<bool> Function(List<String> subTaskIds) cancelSubTasks;

  /// Emits a parent [TaskStatusUpdate]
  final void Function(TaskStatusUpdate update) emitStatusUpdate;

  /// Emits a parent [TaskProgressUpdate]
  final void Function(TaskProgressUpdate update) emitProgressUpdate;

  /// Emits `canResume` capability for a parent [LogicalTask]
  final void Function(Task task, bool canResume) emitCanResume;

  /// Optional notification updater hook
  final void Function(LogicalTask task, TaskStatus? status)? updateNotification;

  /// Resolves fresh [BaseDirectory] paths (keyed by `BaseDirectory.index.toString()`)
  final Future<Map<String, String>> Function()? baseDirectoriesProvider;

  /// Optional override to control retry backoff duration in tests
  final Duration Function(int retries, int retriesRemaining)?
  retryDelayCalculator;

  final Map<String, LogicalTaskHandlerFactory> _factories = {};
  final Map<String, _LogicalTaskRecord> _records = {};
  final Map<String, Future<void>> _taskLocks = {};

  LogicalTaskCoordinator({
    required this.enqueueSubTask,
    required this.pauseSubTask,
    required this.cancelSubTasks,
    required this.emitStatusUpdate,
    required this.emitProgressUpdate,
    required this.emitCanResume,
    this.updateNotification,
    this.baseDirectoriesProvider,
    this.retryDelayCalculator,
  });

  /// Registers [factory] for [protocol].
  void registerHandler(String protocol, LogicalTaskHandlerFactory factory) {
    if (protocol.isEmpty) {
      throw ArgumentError('protocol cannot be empty');
    }
    _factories[protocol] = factory;
  }

  /// Unregisters the handler for [protocol].
  void unregisterHandler(String protocol) {
    _factories.remove(protocol);
  }

  /// Returns true if a handler is registered for [protocol].
  bool hasHandler(String protocol) => _factories.containsKey(protocol);

  /// Returns true if [taskId] belongs to an active/paused [LogicalTask].
  bool hasTask(String taskId) => _records.containsKey(taskId);

  /// Returns active/paused [LogicalTask]s, optionally filtered by [group].
  List<LogicalTask> allTasks({String? group}) => _records.values
      .map((r) => r.task)
      .where((task) => group == null || task.group == group)
      .toList(growable: false);

  /// Returns the [LogicalTask] for [taskId], or `null` if not found.
  LogicalTask? taskForId(String taskId) => _records[taskId]?.task;

  /// Enqueues [task] if a handler is registered for [task.protocol].
  Future<bool> enqueue(
    LogicalTask task, {
    bool skipEnqueuedStatusUpdate = false,
  }) async {
    final factory = _factories[task.protocol];
    if (factory == null) {
      _log.warning(
        'No LogicalTaskHandler registered for protocol "${task.protocol}" '
        '(taskId: ${task.taskId})',
      );
      return false;
    }
    final baseDirs = await _resolveBaseDirectories();
    final safeId = _sanitizeTaskId(task.taskId);
    final relWorkDir = p.posix.join(_logicalTasksSubdir, safeId, 'work');
    final taskRootDir = Directory(
      p.join(
        baseDirs[BaseDirectory.applicationSupport.index.toString()]!,
        _logicalTasksSubdir,
        safeId,
      ),
    );
    final record = _LogicalTaskRecord(
      task: task,
      taskRootDir: taskRootDir,
      workingDirectoryRelativePath: relWorkDir,
      status: TaskStatus.enqueued,
    );
    _records[task.taskId] = record;
    await _persistRecord(record);
    if (!skipEnqueuedStatusUpdate) {
      emitStatusUpdate(TaskStatusUpdate(task, TaskStatus.enqueued));
      updateNotification?.call(task, TaskStatus.enqueued);
    }
    if (task.allowPause) {
      emitCanResume(task, true);
    }

    await _serialized(task.taskId, () async {
      final current = _records[task.taskId];
      if (current == null || current.status.isFinalState) {
        return;
      }
      current.status = TaskStatus.running;
      await _persistRecord(current);
      emitStatusUpdate(TaskStatusUpdate(current.task, TaskStatus.running));
      updateNotification?.call(current.task, TaskStatus.running);
      await _dispatchAndProcess(
        current,
        factory(),
        LogicalTaskEventType.start,
      );
    });
    return true;
  }

  /// Pauses the [LogicalTask] with [taskId].
  Future<bool> pause(String taskId) async {
    final record = _records[taskId];
    if (record == null || !record.task.allowPause) {
      return false;
    }
    final factory = _factories[record.task.protocol];
    if (factory == null) {
      return false;
    }
    return _serialized(taskId, () async {
      final current = _records[taskId];
      if (current == null || current.status.isFinalState) {
        return false;
      }
      await _dispatchAndProcess(current, factory(), LogicalTaskEventType.pause);
      return true;
    });
  }

  /// Resumes a paused [LogicalTask].
  Future<bool> resume(LogicalTask task) async {
    var record = _records[task.taskId];
    if (record == null) {
      record = await _tryLoadPersistedRecord(task.taskId);
      if (record != null) {
        _records[task.taskId] = record;
      }
    }
    if (record == null) {
      return false;
    }
    final factory = _factories[record.task.protocol];
    if (factory == null) {
      return false;
    }
    return _serialized(task.taskId, () async {
      final current = _records[task.taskId];
      if (current == null || current.status.isFinalState) {
        return false;
      }
      current.task = task;
      await _dispatchAndProcess(
        current,
        factory(),
        LogicalTaskEventType.resume,
      );
      return true;
    });
  }

  /// Cancels the [LogicalTask] with [taskId].
  Future<bool> cancel(String taskId) async {
    final record = _records[taskId];
    if (record == null) {
      return false;
    }
    return _serialized(taskId, () async {
      final current = _records[taskId];
      if (current == null) {
        return false;
      }
      current.cancelAllTimers();
      final factory = _factories[current.task.protocol];
      if (factory != null) {
        await _dispatchAndProcess(
          current,
          factory(),
          LogicalTaskEventType.cancel,
        );
      } else {
        await _finalizeRecord(
          current,
          TaskStatusUpdate(current.task, TaskStatus.canceled),
        );
      }
      return true;
    });
  }

  /// Cancels all active/paused [LogicalTask]s in [group] and returns count.
  Future<int> reset(String group) async {
    final matchingIds = _records.values
        .where((r) => r.task.group == group)
        .map((r) => r.task.taskId)
        .toList(growable: false);
    var count = 0;
    for (final id in matchingIds) {
      if (await cancel(id)) {
        count++;
      }
    }
    return count;
  }

  /// Handles a sub-task status update if [update.task] belongs to a [LogicalTask].
  ///
  /// Returns `true` if the update was intercepted as a sub-task update.
  Future<bool> handleSubTaskStatusUpdate(TaskStatusUpdate update) async {
    final subTaskOptions = update.task.options?.subTaskOptions;
    if (subTaskOptions == null) {
      return false;
    }
    final parentId = subTaskOptions.parentTaskId;
    await _serialized(parentId, () async {
      final record = _records[parentId];
      if (record == null || record.status.isFinalState) {
        return;
      }
      final subTask = update.task;
      final subId = subTask.taskId;

      // Native auto-retry for failed sub-tasks with retries remaining
      if (update.status == TaskStatus.failed &&
          subTask.retriesRemaining > 0 &&
          record.status != TaskStatus.paused) {
        final nextRetriesRemaining = subTask.retriesRemaining - 1;
        final retryTask = subTask.copyWith(
          retriesRemaining: nextRetriesRemaining,
        );
        record.subTasksById[subId] = retryTask;
        record.subTaskProgress[subId] = 0.0;
        final waitDuration =
            retryDelayCalculator?.call(subTask.retries, nextRetriesRemaining) ??
            Duration(
              seconds:
                  2 <<
                  min(max(0, subTask.retries - nextRetriesRemaining - 1), 8),
            );
        await _persistRecord(record);
        record.pendingDelayTimers[subId]?.cancel();
        record.pendingDelayTimers[subId] = Timer(waitDuration, () {
          unawaited(
            _serialized(parentId, () async {
              record.pendingDelayTimers.remove(subId);
              final current = _records[parentId];
              if (current == null ||
                  current.status.isFinalState ||
                  current.status == TaskStatus.paused ||
                  !current.activeSubTaskIds.contains(subId)) {
                return;
              }
              final savedResume = current.savedSubTaskResumeData.remove(subId);
              await enqueueSubTask(retryTask, resumeData: savedResume);
            }),
          );
        });
        return;
      }

      // Suppress expected pause/cancel sub-task events while parent is paused
      if (record.status == TaskStatus.paused &&
          (update.status == TaskStatus.paused ||
              update.status == TaskStatus.canceled)) {
        record.pendingDelayTimers.remove(subId)?.cancel();
        if (update.status == TaskStatus.paused) {
          record.activeSubTaskIds.remove(subId);
          record.pausedSubTaskIds.add(subId);
          record.subTasksById[subId] = subTask;
          await _persistRecord(record);
        }
        return;
      }

      if (update.status.isFinalState) {
        record.pendingDelayTimers.remove(subId)?.cancel();
        record.activeSubTaskIds.remove(subId);
        record.pausedSubTaskIds.remove(subId);
        record.subTaskProgress.remove(subId);
        record.subTasksById.remove(subId);
        final weight = record.subTaskWeights.remove(subId);
        if (update.status == TaskStatus.complete && weight != null) {
          record.baseProgress = (record.baseProgress + weight).clamp(
            0.0,
            0.999,
          );
        }
        if (update.status == TaskStatus.complete) {
          record.savedSubTaskResumeData.remove(subId);
        }
      } else if (update.status == TaskStatus.paused) {
        record.pendingDelayTimers.remove(subId)?.cancel();
        record.activeSubTaskIds.remove(subId);
        record.pausedSubTaskIds.add(subId);
        record.subTasksById[subId] = subTask;
        if (record.status == TaskStatus.paused) {
          await _persistRecord(record);
          return;
        }
      } else {
        // Ignore intermediate enqueued/running/waitingToRetry updates from sub-tasks
        return;
      }

      final factory = _factories[record.task.protocol];
      if (factory == null) {
        await _finalizeRecord(
          record,
          TaskStatusUpdate(
            record.task,
            TaskStatus.failed,
            TaskException(
              'Missing LogicalTaskHandler for protocol "${record.task.protocol}"',
            ),
          ),
        );
        return;
      }
      await _dispatchAndProcess(
        record,
        factory(),
        LogicalTaskEventType.subTaskStatusUpdate,
        subTaskStatusUpdate: update,
      );
    });
    return true;
  }

  /// Handles a sub-task progress update in-process using weights, without waking
  /// the handler. Returns `true` if [update.task] is a sub-task.
  bool handleSubTaskProgressUpdate(TaskProgressUpdate update) {
    final subTaskOptions = update.task.options?.subTaskOptions;
    if (subTaskOptions == null) {
      return false;
    }
    final record = _records[subTaskOptions.parentTaskId];
    if (record == null ||
        record.status.isFinalState ||
        record.status == TaskStatus.paused) {
      return true;
    }
    final p = update.progress;
    if (p < 0.0 || p > 1.0) {
      return true;
    }
    final weight =
        subTaskOptions.progressWeight ??
        record.subTaskWeights[update.task.taskId];
    if (weight == null) {
      return true;
    }
    record.subTaskProgress[update.task.taskId] = p;
    var weightedSum = 0.0;
    for (final entry in record.subTaskProgress.entries) {
      final w = record.subTaskWeights[entry.key] ?? 0.0;
      weightedSum += w * entry.value;
    }
    final total = (record.baseProgress + weightedSum).clamp(0.0, 0.999);
    final now = DateTime.now();
    final elapsedMs = now
        .difference(record.lastProgressEmitTime)
        .inMilliseconds;
    final delta = (total - record.lastEmittedProgress).abs();
    if (delta >= 0.02 || (elapsedMs >= 500 && delta >= 0.005)) {
      record.lastProgressEmitTime = now;
      record.lastEmittedProgress = total;
      emitProgressUpdate(TaskProgressUpdate(record.task, total));
    }
    return true;
  }

  /// Handles [ResumeData] emitted by a child sub-task.
  ///
  /// Returns `true` if [resumeData.task] is a sub-task.
  Future<bool> handleSubTaskResumeData(ResumeData resumeData) async {
    final subTaskOptions = resumeData.task.options?.subTaskOptions;
    if (subTaskOptions == null) {
      return false;
    }
    final parentId = subTaskOptions.parentTaskId;
    await _serialized(parentId, () async {
      final record = _records[parentId];
      if (record == null || record.status.isFinalState) {
        return;
      }
      record.savedSubTaskResumeData[resumeData.taskId] = resumeData;
      await _persistRecord(record);
      if (record.status == TaskStatus.paused) {
        return;
      }
      final factory = _factories[record.task.protocol];
      if (factory != null) {
        await _dispatchAndProcess(
          record,
          factory(),
          LogicalTaskEventType.subTaskResumeData,
          subTaskResumeData: resumeData,
        );
      }
    });
    return true;
  }

  /// Clears all in-memory records and pending timers (used during destroy).
  void clear() {
    for (final record in _records.values) {
      record.cancelAllTimers();
    }
    _records.clear();
    _taskLocks.clear();
  }

  Future<void> _dispatchAndProcess(
    _LogicalTaskRecord record,
    LogicalTaskHandler handler,
    LogicalTaskEventType eventType, {
    TaskStatusUpdate? subTaskStatusUpdate,
    ResumeData? subTaskResumeData,
  }) async {
    final baseDirs = await _resolveBaseDirectories();
    final event = LogicalTaskEvent(
      protocol: record.task.protocol,
      eventType: eventType,
      logicalTask: record.task,
      state: record.state,
      activeSubTaskIds: record.activeSubTaskIds.toList(growable: false),
      workingDirectoryRelativePath: record.workingDirectoryRelativePath,
      baseDirectories: baseDirs,
      subTaskStatusUpdate: subTaskStatusUpdate,
      subTaskResumeData: subTaskResumeData,
    );
    final response = await dispatchLogicalTaskEvent(
      event,
      handlerOverride: handler,
    );
    await _processResponse(record, response);
  }

  Future<void> _processResponse(
    _LogicalTaskRecord record,
    LogicalTaskResponse response,
  ) async {
    if (response.updatedState != null) {
      record.state = Map<String, dynamic>.from(response.updatedState!);
    }

    if (response.cancelAllSubTasks) {
      record.cancelAllTimers();
      final toCancel = <String>{
        ...record.activeSubTaskIds,
        ...record.pausedSubTaskIds,
      }.toList(growable: false);
      record.activeSubTaskIds.clear();
      record.pausedSubTaskIds.clear();
      record.subTaskWeights.clear();
      record.subTaskProgress.clear();
      record.subTasksById.clear();
      if (toCancel.isNotEmpty) {
        await cancelSubTasks(toCancel);
      }
    } else if (response.taskIdsToCancel != null &&
        response.taskIdsToCancel!.isNotEmpty) {
      for (final id in response.taskIdsToCancel!) {
        record.pendingDelayTimers.remove(id)?.cancel();
        record.activeSubTaskIds.remove(id);
        record.pausedSubTaskIds.remove(id);
        record.subTaskWeights.remove(id);
        record.subTaskProgress.remove(id);
        record.subTasksById.remove(id);
      }
      await cancelSubTasks(response.taskIdsToCancel!);
    }

    if (response.pauseAllSubTasks) {
      final activeIds = record.activeSubTaskIds.toList(growable: false);
      for (final id in activeIds) {
        record.pendingDelayTimers.remove(id)?.cancel();
        final subTask = record.subTasksById[id];
        if (subTask != null) {
          final paused = await pauseSubTask(subTask);
          record.activeSubTaskIds.remove(id);
          record.pausedSubTaskIds.add(id);
          if (!paused) {
            await cancelSubTasks([id]);
          }
        }
      }
    } else if (response.taskIdsToPause != null &&
        response.taskIdsToPause!.isNotEmpty) {
      for (final id in response.taskIdsToPause!) {
        record.pendingDelayTimers.remove(id)?.cancel();
        final subTask = record.subTasksById[id];
        if (subTask != null) {
          final paused = await pauseSubTask(subTask);
          record.activeSubTaskIds.remove(id);
          record.pausedSubTaskIds.add(id);
          if (!paused) {
            await cancelSubTasks([id]);
          }
        }
      }
    }

    if (response.resumeAllSubTasks && record.pausedSubTaskIds.isNotEmpty) {
      final pausedIds = record.pausedSubTaskIds.toList(growable: false);
      record.pausedSubTaskIds.clear();
      for (final id in pausedIds) {
        final subTask = record.subTasksById[id];
        if (subTask != null) {
          record.activeSubTaskIds.add(id);
          final resumeData = record.savedSubTaskResumeData.remove(id);
          await enqueueSubTask(subTask, resumeData: resumeData);
        }
      }
    }

    if (response.tasksToEnqueue != null) {
      for (final req in response.tasksToEnqueue!) {
        final stampedOptions = (req.task.options ?? TaskOptions()).copyWith(
          subTaskOptions: SubTaskOptions(
            record.task.taskId,
            req.progressWeight,
          ),
        );
        final subTask = req.task.copyWith(options: stampedOptions);
        final subId = subTask.taskId;
        record.activeSubTaskIds.add(subId);
        record.subTasksById[subId] = subTask;
        if (req.progressWeight != null) {
          record.subTaskWeights[subId] = req.progressWeight!;
        }
        if (req.resumeData != null) {
          record.savedSubTaskResumeData[subId] = req.resumeData!;
        }
        if (req.delay != null && req.delay! > Duration.zero) {
          record.pendingDelayTimers[subId]?.cancel();
          record.pendingDelayTimers[subId] = Timer(req.delay!, () {
            unawaited(
              _serialized(record.task.taskId, () async {
                record.pendingDelayTimers.remove(subId);
                final current = _records[record.task.taskId];
                if (current == null ||
                    current.status.isFinalState ||
                    current.status == TaskStatus.paused ||
                    !current.activeSubTaskIds.contains(subId)) {
                  return;
                }
                final savedResume = current.savedSubTaskResumeData.remove(
                  subId,
                );
                await enqueueSubTask(
                  subTask,
                  resumeData: savedResume ?? req.resumeData,
                );
              }),
            );
          });
        } else {
          final savedResume = record.savedSubTaskResumeData.remove(subId);
          final ok = await enqueueSubTask(
            subTask,
            resumeData: savedResume ?? req.resumeData,
          );
          if (!ok) {
            _log.warning(
              'Failed to enqueue sub-task $subId for LogicalTask ${record.task.taskId}',
            );
            record.activeSubTaskIds.remove(subId);
            record.subTaskWeights.remove(subId);
            record.subTasksById.remove(subId);
          }
        }
      }
    }

    if (response.canResume != null) {
      emitCanResume(record.task, response.canResume!);
    }

    if (response.progress != null) {
      final p = response.progress!.clamp(0.0, 1.0);
      record.baseProgress = p;
      record.lastEmittedProgress = p;
      record.lastProgressEmitTime = DateTime.now();
      emitProgressUpdate(
        TaskProgressUpdate(
          record.task,
          p,
          response.expectedFileSize ?? -1,
          response.networkSpeed ?? -1,
          response.timeRemaining ?? const Duration(seconds: -1),
        ),
      );
    }

    final targetStatus = response.statusUpdate?.status ?? response.status;
    if (targetStatus != null) {
      final previousStatus = record.status;
      final statusUpdate =
          response.statusUpdate ?? TaskStatusUpdate(record.task, targetStatus);
      record.status = targetStatus;
      if (targetStatus.isFinalState) {
        await _finalizeRecord(
          record,
          statusUpdate,
          emitProgressSentinel: response.progress == null,
        );
        return;
      } else {
        final shouldEmitStatus =
            !(targetStatus == TaskStatus.running &&
                previousStatus == TaskStatus.running &&
                response.statusUpdate == null);
        if (targetStatus == TaskStatus.paused) {
          emitProgressUpdate(TaskProgressUpdate(record.task, progressPaused));
        } else if (targetStatus == TaskStatus.running &&
            response.progress == null &&
            shouldEmitStatus) {
          emitProgressUpdate(
            TaskProgressUpdate(record.task, record.baseProgress),
          );
        }
        if (shouldEmitStatus) {
          emitStatusUpdate(statusUpdate);
          updateNotification?.call(record.task, targetStatus);
        }
      }
    }

    await _persistRecord(record);

    if (!record.status.isFinalState &&
        record.status != TaskStatus.paused &&
        record.activeSubTaskIds.isEmpty &&
        record.pendingDelayTimers.isEmpty) {
      _log.warning(
        'LogicalTask ${record.task.taskId} (${record.task.protocol}) has no '
        'active sub-tasks or pending timers and is not paused or final',
      );
    }
  }

  Future<void> _finalizeRecord(
    _LogicalTaskRecord record,
    TaskStatusUpdate finalUpdate, {
    bool emitProgressSentinel = true,
  }) async {
    record.cancelAllTimers();
    if (record.activeSubTaskIds.isNotEmpty ||
        record.pausedSubTaskIds.isNotEmpty) {
      final remaining = <String>{
        ...record.activeSubTaskIds,
        ...record.pausedSubTaskIds,
      }.toList(growable: false);
      record.activeSubTaskIds.clear();
      record.pausedSubTaskIds.clear();
      await cancelSubTasks(remaining);
    }
    if (emitProgressSentinel) {
      final sentinel = switch (finalUpdate.status) {
        .complete => progressComplete,
        .failed => progressFailed,
        .canceled => progressCanceled,
        .notFound => progressNotFound,
        .paused => progressPaused,
        _ => null,
      };
      if (sentinel != null) {
        emitProgressUpdate(TaskProgressUpdate(record.task, sentinel));
      }
    }
    emitStatusUpdate(finalUpdate);
    updateNotification?.call(record.task, finalUpdate.status);
    try {
      await record.task.options?.onTaskFinishedCallBack?.call(finalUpdate);
    } catch (e) {
      _log.warning(
        'Error in onTaskFinished callback for LogicalTask '
        '${record.task.taskId}: $e',
      );
    }
    _records.remove(record.task.taskId);
    await _deleteRecordDirectory(record.taskRootDir);
  }

  Future<T> _serialized<T>(
    String logicalTaskId,
    Future<T> Function() computation,
  ) {
    final prev = _taskLocks[logicalTaskId] ?? Future<void>.value();
    final completer = Completer<void>();
    final next = completer.future;
    _taskLocks[logicalTaskId] = next;
    return prev.catchError((_) {}).then((_) async {
      try {
        return await computation();
      } finally {
        completer.complete();
        if (identical(_taskLocks[logicalTaskId], next)) {
          _taskLocks.remove(logicalTaskId);
        }
      }
    });
  }

  Future<Map<String, String>> _resolveBaseDirectories() async {
    if (baseDirectoriesProvider != null) {
      return baseDirectoriesProvider!();
    }
    final map = <String, String>{};
    for (final dir in BaseDirectory.values) {
      map[dir.index.toString()] = await Task.baseDirectoryPath(dir);
    }
    return map;
  }

  Future<void> _persistRecord(_LogicalTaskRecord record) async {
    try {
      if (!await record.taskRootDir.exists()) {
        await record.taskRootDir.create(recursive: true);
      }
      final file = File(p.join(record.taskRootDir.path, 'record.json'));
      final tmpFile = File('${file.path}.tmp');
      await tmpFile.writeAsString(jsonEncode(record.toJson()));
      await tmpFile.rename(file.path);
    } catch (e) {
      _log.warning(
        'Failed to persist LogicalTask record ${record.task.taskId}: $e',
      );
    }
  }

  Future<_LogicalTaskRecord?> _tryLoadPersistedRecord(String taskId) async {
    try {
      final baseDirs = await _resolveBaseDirectories();
      final appSupport =
          baseDirs[BaseDirectory.applicationSupport.index.toString()];
      if (appSupport == null) return null;
      final safeId = _sanitizeTaskId(taskId);
      final taskRootDir = Directory(
        p.join(appSupport, _logicalTasksSubdir, safeId),
      );
      final file = File(p.join(taskRootDir.path, 'record.json'));
      if (!await file.exists()) return null;
      final json = Map<String, dynamic>.from(
        jsonDecode(await file.readAsString()) as Map,
      );
      return _LogicalTaskRecord.fromJson(json, taskRootDir);
    } catch (e) {
      _log.fine('Could not load persisted record for $taskId: $e');
      return null;
    }
  }

  Future<void> _deleteRecordDirectory(Directory dir) async {
    try {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
    } catch (e) {
      _log.fine('Failed to clean up directory ${dir.path}: $e');
    }
  }

  static String _sanitizeTaskId(String taskId) {
    final prefix = taskId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final trimmed = prefix.length > 32 ? prefix.substring(0, 32) : prefix;
    // 64-bit FNV-1a hash in hex ensures uniqueness across distinct taskIds
    var hash = 0xcbf29ce484222325;
    for (final byte in utf8.encode(taskId)) {
      hash ^= byte;
      hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
    }
    final hexHash = hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
    return '${trimmed.isEmpty ? "task" : trimmed}_$hexHash';
  }
}

final class _LogicalTaskRecord {
  LogicalTask task;
  final Directory taskRootDir;
  final String workingDirectoryRelativePath;
  Map<String, dynamic> state;
  TaskStatus status;
  double baseProgress;
  final Map<String, double> subTaskWeights;
  final Set<String> activeSubTaskIds;
  final Set<String> pausedSubTaskIds;
  final Map<String, Task> subTasksById;
  final Map<String, ResumeData> savedSubTaskResumeData;

  // Ephemeral in-memory fields
  final Map<String, double> subTaskProgress = {};
  final Map<String, Timer> pendingDelayTimers = {};
  DateTime lastProgressEmitTime = DateTime.fromMillisecondsSinceEpoch(0);
  double lastEmittedProgress = -1.0;

  _LogicalTaskRecord({
    required this.task,
    required this.taskRootDir,
    required this.workingDirectoryRelativePath,
    Map<String, dynamic>? state,
    required this.status,
    this.baseProgress = 0.0,
    Map<String, double>? subTaskWeights,
    Set<String>? activeSubTaskIds,
    Set<String>? pausedSubTaskIds,
    Map<String, Task>? subTasksById,
    Map<String, ResumeData>? savedSubTaskResumeData,
  }) : state = state ?? {},
       subTaskWeights = subTaskWeights ?? {},
       activeSubTaskIds = activeSubTaskIds ?? {},
       pausedSubTaskIds = pausedSubTaskIds ?? {},
       subTasksById = subTasksById ?? {},
       savedSubTaskResumeData = savedSubTaskResumeData ?? {};

  void cancelAllTimers() {
    for (final timer in pendingDelayTimers.values) {
      timer.cancel();
    }
    pendingDelayTimers.clear();
  }

  Map<String, dynamic> toJson() => {
    'task': task.toJson(),
    'workingDirectoryRelativePath': workingDirectoryRelativePath,
    'state': state,
    'status': status.index,
    'baseProgress': baseProgress,
    'subTaskWeights': subTaskWeights,
    'activeSubTaskIds': activeSubTaskIds.toList(growable: false),
    'pausedSubTaskIds': pausedSubTaskIds.toList(growable: false),
    'subTasksById': subTasksById.map((k, v) => MapEntry(k, v.toJson())),
    'savedSubTaskResumeData': savedSubTaskResumeData.map(
      (k, v) => MapEntry(k, v.toJson()),
    ),
  };

  factory _LogicalTaskRecord.fromJson(
    Map<String, dynamic> json,
    Directory taskRootDir,
  ) => _LogicalTaskRecord(
    task: LogicalTask.fromJson(Map<String, dynamic>.from(json['task'] as Map)),
    taskRootDir: taskRootDir,
    workingDirectoryRelativePath:
        json['workingDirectoryRelativePath'] as String,
    state: json['state'] != null
        ? Map<String, dynamic>.from(json['state'] as Map)
        : {},
    status: TaskStatus.values[(json['status'] as num).toInt()],
    baseProgress: (json['baseProgress'] as num?)?.toDouble() ?? 0.0,
    subTaskWeights: json['subTaskWeights'] != null
        ? Map<String, dynamic>.from(json['subTaskWeights'] as Map)
              .map((k, v) => MapEntry(k, (v as num).toDouble()))
        : {},
    activeSubTaskIds: json['activeSubTaskIds'] != null
        ? Set<String>.from(json['activeSubTaskIds'] as List)
        : {},
    pausedSubTaskIds: json['pausedSubTaskIds'] != null
        ? Set<String>.from(json['pausedSubTaskIds'] as List)
        : {},
    subTasksById: json['subTasksById'] != null
        ? Map<String, dynamic>.from(json['subTasksById'] as Map).map(
            (k, v) => MapEntry(
              k,
              Task.createFromJson(Map<String, dynamic>.from(v as Map)),
            ),
          )
        : {},
    savedSubTaskResumeData: json['savedSubTaskResumeData'] != null
        ? Map<String, dynamic>.from(json['savedSubTaskResumeData'] as Map).map(
            (k, v) => MapEntry(
              k,
              ResumeData.fromJson(Map<String, dynamic>.from(v as Map)),
            ),
          )
        : {},
  );
}
