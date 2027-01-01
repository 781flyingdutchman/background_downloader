import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:async/async.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import '../base_downloader.dart';
import '../chunk.dart';
import '../exceptions.dart';
import '../file_downloader.dart';
import '../logical_task/logical_task_coordinator.dart';
import '../logical_task/logical_task_models.dart';
import '../models.dart';
import '../task.dart';
import '../utils.dart';
import 'isolate.dart';

const okResponses = [200, 201, 202, 203, 204, 205, 206];

final class _DependentEntry(
  final Task task,
  final Set<String> remainingIds,
  final TaskStatus? requiresStatus,
  final DateTime createdAt, {
  bool matchedAny = false,
}) {
  bool matchedAny = matchedAny;
}

enum _DependencyDecisionKind { startImmediately, wait, discard }

/// Implementation of download functionality for desktop platforms
///
/// On desktop (MacOS, Linux, Windows) the download and upload are implemented
/// in Dart, as there is no native platform equivalent of URLSession or
/// WorkManager as there is on iOS and Android
final class DesktopDownloader._internal() extends BaseDownloader {
  static final _log = Logger('DesktopDownloader');
  static const unlimited = 1 << 20;
  static var maxResponseBodyBytes = 10 * 1024 * 1024; // 10 MB default cap
  static var maxErrorBodyBytes = 256 * 1024; // 256 KB default error body cap
  static const _recentCompletionWindow = Duration(seconds: 10);
  static const _dependentExpirationWindow = Duration(hours: 24);
  static const _purgeEveryNAccesses = 100;

  var maxConcurrent = 10;
  var maxConcurrentByHost = unlimited;
  var maxConcurrentByGroup = unlimited;
  static final DesktopDownloader _singleton = DesktopDownloader._internal();
  final _queue = PriorityQueue<Task>();
  final _running = Queue<Task>(); // subset that is running
  final _scheduledTasks = <String, (Task, Timer)>{};
  final _dependentTasks = <String, _DependentEntry>{};
  final _recentCompletions = <String, (TaskStatus, DateTime, String)>{};
  var _dependentStoreAccessCount = 0;
  final _resume = <Task>{};
  final _subTaskResumeData = <String, ResumeData>{};
  final _isolateSendPorts =
      <Task, SendPort?>{}; // isolate SendPort for running task
  late final LogicalTaskCoordinator _logicalTaskCoordinator =
      LogicalTaskCoordinator(
        enqueueSubTask: _enqueueSubTask,
        pauseSubTask: pause,
        cancelSubTasks: cancelPlatformTasksWithIds,
        emitStatusUpdate: processStatusUpdate,
        emitProgressUpdate: super.processProgressUpdate,
        emitCanResume: setCanResume,
      );
  static final Map<String, http.Client> _clientsCache = {};
  static final Map<String, http.Client> _rawClientsCache = {};
  static http.Client? _defaultClient;
  static http.Client? _defaultRawClient;
  static Duration? _requestTimeout;
  static var _proxy = <String, dynamic>{}; // 'address' and 'port'
  static var _bypassTLSCertificateValidation = false;
  static var _mtlsConfigs = <MTLSConfig>[];
  static int _skipExistingFiles = -1;
  static String? tempFilePath;
  static bool allowResumeOnWeakEtag = false;

  factory() => _singleton;

  @override
  Future<bool> registerLogicalTaskHandler({
    required String protocol,
    required LogicalTaskHandlerFactory factory,
    bool registerPlugins = false,
  }) async {
    _logicalTaskCoordinator.registerHandler(protocol, factory);
    return true;
  }

  @override
  Future<void> unregisterLogicalTaskHandler(String protocol) async {
    _logicalTaskCoordinator.unregisterHandler(protocol);
  }

  bool _validateTaskUrls(Task task) {
    if (task is LogicalTask) {
      return true;
    }
    try {
      Uri.decodeFull(task.url);
      if (!isValidHttpUrl(task.url)) {
        _log.fine(
          'Invalid or unsupported url scheme for taskId ${task.taskId}',
        );
        return false;
      }
      if (task case ParallelDownloadTask(:final urls)) {
        for (final chunkUrl in urls) {
          Uri.decodeFull(chunkUrl);
          if (!isValidHttpUrl(chunkUrl)) {
            _log.fine(
              'Invalid or unsupported url scheme in ParallelDownloadTask ${task.taskId}',
            );
            return false;
          }
        }
      }
    } catch (e) {
      _log.fine('Invalid url for taskId ${task.taskId} error: $e');
      return false;
    }
    return true;
  }

  Future<bool> _enqueueSubTask(Task task, {ResumeData? resumeData}) async {
    if (!_validateTaskUrls(task)) {
      return false;
    }
    if (resumeData != null) {
      _subTaskResumeData[task.taskId] = resumeData;
      _resume.add(task);
    }
    _queue.add(task);
    _advanceQueue();
    return true;
  }

  @override
  Future<bool> enqueue(Task task) async {
    if (!_validateTaskUrls(task)) {
      return false;
    }
    _scheduledTasks.remove(task.taskId)?.$2.cancel();
    _dependentTasks.remove(task.taskId);
    if (!_resume.contains(task)) {
      final (decision, remainingIds, matchedAny) = _evaluateDependencies(task);
      switch (decision) {
        case _DependencyDecisionKind.discard:
          return false;
        case _DependencyDecisionKind.wait:
          if (task is LogicalTask &&
              !_logicalTaskCoordinator.hasHandler(task.protocol)) {
            _log.warning(
              'No LogicalTaskHandler registered for protocol "${task.protocol}" '
              '(taskId: ${task.taskId})',
            );
            return false;
          }
          await super.enqueue(task);
          _dependentTasks[task.taskId] = _DependentEntry(
            task,
            remainingIds,
            task.options?.startAfterRequires,
            DateTime.now().toUtc(),
            matchedAny: matchedAny,
          );
          processStatusUpdate(TaskStatusUpdate(task, TaskStatus.enqueued));
          return true;
        case _DependencyDecisionKind.startImmediately:
          break;
      }
    }
    await super.enqueue(task);
    return _enqueueReadyTask(task, skipEnqueuedStatusUpdate: false);
  }

  Future<bool> _enqueueReadyTask(
    Task task, {
    required bool skipEnqueuedStatusUpdate,
  }) async {
    final earliest = task.options?.earliestStartTime;
    final delay = earliest?.difference(DateTime.now().toUtc());
    if (task is LogicalTask) {
      if (delay != null && delay > Duration.zero) {
        if (!_logicalTaskCoordinator.hasHandler(task.protocol)) {
          _log.warning(
            'No LogicalTaskHandler registered for protocol "${task.protocol}" '
            '(taskId: ${task.taskId})',
          );
          return false;
        }
        _scheduleTask(
          task,
          delay,
          skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate,
        );
        return true;
      }
      final enqueued = await _logicalTaskCoordinator.enqueue(
        task,
        skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate,
      );
      if (!enqueued) {
        clearCanResumeTask(task);
      }
      return enqueued;
    }
    if (!_resume.contains(task) && delay != null && delay > Duration.zero) {
      if (task is ParallelDownloadTask) {
        _log.warning(
          'earliestStartTime is not supported for ParallelDownloadTask '
          '${task.taskId}; starting immediately',
        );
      } else {
        _scheduleTask(
          task,
          delay,
          skipEnqueuedStatusUpdate: skipEnqueuedStatusUpdate,
        );
        return true;
      }
    }
    for (final existing
        in _queue.unorderedElements
            .where((e) => e.taskId == task.taskId)
            .toList()) {
      _queue.remove(existing);
    }
    _queue.add(task);
    if (!skipEnqueuedStatusUpdate) {
      processStatusUpdate(TaskStatusUpdate(task, TaskStatus.enqueued));
    }
    _advanceQueue();
    return true;
  }

  void _scheduleTask(
    Task task,
    Duration delay, {
    bool skipEnqueuedStatusUpdate = false,
  }) {
    if (!skipEnqueuedStatusUpdate) {
      processStatusUpdate(TaskStatusUpdate(task, TaskStatus.enqueued));
    }
    final timer = Timer(
      delay,
      () => unawaited(_fireScheduledTask(task.taskId)),
    );
    _scheduledTasks[task.taskId] = (task, timer);
  }

  /// Exposed for testing the modulo-100 24-hour purge counter behavior.
  @visibleForTesting
  int get dependentStoreAccessCountForTesting => _dependentStoreAccessCount;

  /// Purges dependent tasks older than 24 hours relative to [now] (for testing).
  @visibleForTesting
  void purgeExpiredDependentTasksForTesting({DateTime? now}) {
    _maybePurgeExpiredDependents(now);
  }

  /// Resets in-memory dependency and recent-completion state (for testing).
  @visibleForTesting
  void resetDependentStateForTesting() {
    _dependentTasks.clear();
    _recentCompletions.clear();
    _dependentStoreAccessCount = 0;
  }

  void _maybePurgeExpiredDependents([DateTime? now]) {
    _dependentStoreAccessCount += 1;
    if (_dependentStoreAccessCount % _purgeEveryNAccesses != 0) {
      return;
    }
    _purgeExpiredDependents(now ?? DateTime.now().toUtc());
  }

  void _purgeExpiredDependents(DateTime now) {
    final expired = _dependentTasks.values
        .where(
          (entry) =>
              now.difference(entry.createdAt) >= _dependentExpirationWindow,
        )
        .toList(growable: false);
    for (final entry in expired) {
      _dependentTasks.remove(entry.task.taskId);
    }
    for (final entry in expired) {
      processStatusUpdate(TaskStatusUpdate(entry.task, TaskStatus.canceled));
    }
  }

  bool _isTaskActive(String taskId) =>
      _logicalTaskCoordinator.hasTask(taskId) ||
      _dependentTasks.containsKey(taskId) ||
      _scheduledTasks.containsKey(taskId) ||
      tasksWaitingToRetry.any((t) => t.taskId == taskId) ||
      _queue.unorderedElements.any((t) => t.taskId == taskId) ||
      _running.any((t) => t.taskId == taskId);

  bool _hasDependencyCycle(String taskId, List<String> dependencyIds) {
    final visited = <String>{};
    final stack = List<String>.from(dependencyIds);
    while (stack.isNotEmpty) {
      final current = stack.removeLast();
      if (current == taskId) {
        return true;
      }
      if (!visited.add(current)) {
        continue;
      }
      final entry = _dependentTasks[current];
      if (entry != null) {
        stack.addAll(entry.remainingIds);
      }
    }
    return false;
  }

  bool _isAnyMatchMode(TaskStatus? requiresStatus) =>
      requiresStatus != null && requiresStatus != TaskStatus.complete;

  (_DependencyDecisionKind, Set<String>, bool) _evaluateDependencies(
    Task task,
  ) {
    final now = DateTime.now().toUtc();
    _maybePurgeExpiredDependents(now);
    final deps = task.options?.startAfterTaskIds;
    if (deps == null || deps.isEmpty) {
      return (_DependencyDecisionKind.startImmediately, const {}, false);
    }
    final requiresStatus = task.options?.startAfterRequires;
    if (requiresStatus != null && !requiresStatus.isFinalState) {
      return (_DependencyDecisionKind.discard, const {}, false);
    }
    if (_hasDependencyCycle(task.taskId, deps)) {
      _log.info('Dependency cycle detected for taskId ${task.taskId}');
      return (_DependencyDecisionKind.discard, const {}, false);
    }
    final anyMatchMode = _isAnyMatchMode(requiresStatus);
    var matchedAny = false;
    final remaining = <String>{};
    for (final depId in deps) {
      if (_isTaskActive(depId)) {
        remaining.add(depId);
        continue;
      }
      final recent = _recentCompletions[depId];
      if (recent != null) {
        if (now.difference(recent.$2) > _recentCompletionWindow) {
          _recentCompletions.remove(depId);
          return (_DependencyDecisionKind.discard, const {}, false);
        }
        if (anyMatchMode) {
          if (recent.$1 == requiresStatus) {
            matchedAny = true;
          }
        } else if (requiresStatus != null && recent.$1 != requiresStatus) {
          return (_DependencyDecisionKind.discard, const {}, false);
        }
        continue;
      }
      return (_DependencyDecisionKind.discard, const {}, false);
    }
    if (remaining.isEmpty) {
      if (anyMatchMode && !matchedAny) {
        return (_DependencyDecisionKind.discard, const {}, false);
      }
      return (_DependencyDecisionKind.startImmediately, const {}, matchedAny);
    }
    return (_DependencyDecisionKind.wait, remaining, matchedAny);
  }

  void _onTaskFinalStatus(
    String taskId,
    TaskStatus status, {
    required String group,
  }) {
    if (!status.isFinalState) {
      return;
    }
    final now = DateTime.now().toUtc();
    _recentCompletions[taskId] = (status, now, group);
    _recentCompletions.removeWhere(
      (_, entry) => now.difference(entry.$2) > _recentCompletionWindow,
    );
    _maybePurgeExpiredDependents(now);

    final toCancel = <Task>[];
    final toLaunch = <Task>[];
    final currentEntries = _dependentTasks.values.toList(growable: false);
    for (final entry in currentEntries) {
      if (!entry.remainingIds.contains(taskId)) {
        continue;
      }
      if (_isAnyMatchMode(entry.requiresStatus)) {
        if (entry.requiresStatus == status) {
          entry.matchedAny = true;
        }
        entry.remainingIds.remove(taskId);
        if (entry.remainingIds.isEmpty) {
          _dependentTasks.remove(entry.task.taskId);
          if (entry.matchedAny) {
            toLaunch.add(entry.task);
          } else {
            toCancel.add(entry.task);
          }
        }
        continue;
      }
      if (entry.requiresStatus != null && entry.requiresStatus != status) {
        _dependentTasks.remove(entry.task.taskId);
        toCancel.add(entry.task);
        continue;
      }
      entry.remainingIds.remove(taskId);
      if (entry.remainingIds.isEmpty) {
        _dependentTasks.remove(entry.task.taskId);
        toLaunch.add(entry.task);
      }
    }
    for (final canceledTask in toCancel) {
      processStatusUpdate(TaskStatusUpdate(canceledTask, TaskStatus.canceled));
    }
    for (final readyTask in toLaunch) {
      unawaited(
        _enqueueReadyTask(readyTask, skipEnqueuedStatusUpdate: true).then((ok) {
          if (!ok) {
            processStatusUpdate(
              TaskStatusUpdate(
                readyTask,
                TaskStatus.failed,
                TaskException(
                  'Could not start dependent taskId ${readyTask.taskId}',
                ),
              ),
            );
          }
        }),
      );
    }
  }

  Future<void> _fireScheduledTask(String taskId) async {
    final entry = _scheduledTasks.remove(taskId);
    if (entry == null) {
      return;
    }
    final task = entry.$1;
    if (task is LogicalTask) {
      final ok = await _logicalTaskCoordinator.enqueue(
        task,
        skipEnqueuedStatusUpdate: true,
      );
      if (!ok) {
        clearCanResumeTask(task);
        processStatusUpdate(
          TaskStatusUpdate(
            task,
            TaskStatus.failed,
            TaskException(
              'Could not start scheduled LogicalTask ${task.taskId}',
            ),
          ),
        );
      }
      return;
    }
    for (final existing
        in _queue.unorderedElements
            .where((e) => e.taskId == task.taskId)
            .toList()) {
      _queue.remove(existing);
    }
    _queue.add(task);
    _advanceQueue();
  }

  @override
  Future<List<bool>> enqueueAll(Iterable<Task> tasks) async {
    final results = <bool>[];
    for (final task in tasks) {
      results.add(await enqueue(task));
    }
    return results;
  }

  /// Advance the queue if it's not empty and there is room in the run queue
  void _advanceQueue() {
    while (_running.length < maxConcurrent && _queue.isNotEmpty) {
      final task = _getNextTask();
      if (task != null) {
        _running.add(task);
        _executeTask(task)
            .catchError((Object e, StackTrace stackTrace) {
              // an unexpected error must not leave the task without a final
              // status, or keep occupying its slot in the run queue
              _log.warning('Error executing taskId ${task.taskId}: $e');
              _log.fine('Stack trace: $stackTrace');
              if (!_running.contains(task)) {
                return; // final status was already sent
              }
              processStatusUpdate(
                TaskStatusUpdate(
                  task,
                  TaskStatus.failed,
                  TaskException('Error executing task: $e'),
                ),
              );
            })
            .whenComplete(() {
              _remove(task);
              _advanceQueue();
            });
      } else {
        return; // if no suitable task, done
      }
    }
  }

  /// Returns a [Task] to run, or null if no suitable task is available
  Task? _getNextTask() {
    final tasksThatHaveToWait = <Task>[];
    while (_queue.isNotEmpty) {
      final task = _queue.removeFirst();
      if (_numActiveWithHostname(task.hostName) < maxConcurrentByHost &&
          _numActiveWithGroup(task.group) < maxConcurrentByGroup) {
        _queue.addAll(tasksThatHaveToWait); // put back in queue
        return task;
      }
      tasksThatHaveToWait.add(task);
    }
    _queue.addAll(tasksThatHaveToWait); // put back in queue
    return null;
  }

  /// Returns number of tasks active with this [hostname]
  int _numActiveWithHostname(String hostname) => _running.fold(
    0,
    (previousValue, task) =>
        task.hostName == hostname ? previousValue + 1 : previousValue,
  );

  /// Returns number of tasks active with this [group]
  int _numActiveWithGroup(String group) => _running.fold(
    0,
    (previousValue, task) =>
        task.group == group ? previousValue + 1 : previousValue,
  );

  /// Execute this task
  ///
  /// The task runs on an Isolate, which is sent the task information and
  /// which will emit status and progress updates.  These updates will be
  /// 'forwarded' to the [backgroundChannel] and processed by the
  /// [FileDownloader]
  Future<void> _executeTask(Task task) async {
    // Check if the file should be skipped
    // (not possible if the filename will be suggested by the server)
    if (task is DownloadTask && _skipExistingFiles != -1 && task.hasFilename) {
      final filePath = await task.filePath();
      final file = File(filePath);
      if (await file.exists()) {
        final fileSize = await file.length();
        // threshold 0 skips any existing file, including an empty one
        if (_skipExistingFiles == 0 ||
            fileSize > _skipExistingFiles * 1024 * 1024) {
          processStatusUpdate(
            TaskStatusUpdate(task, TaskStatus.complete, null, null, null, 304),
          );
          return;
        }
      }
    }

    final subTaskResumeData = _subTaskResumeData.remove(task.taskId);
    final resumeData = subTaskResumeData ?? await getResumeData(task.taskId);
    if (subTaskResumeData == null && resumeData != null) {
      await removeResumeData(task.taskId);
    }
    final isResume =
        _resume.remove(task) &&
        resumeData != null &&
        resumeData.data.isNotEmpty;
    // spawn an isolate to do the task
    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    errorPort.listen((message) {
      final exceptionDescription = (message as List).first as String;
      final stackTrace = message.last;
      logError(task, exceptionDescription);
      log.fine('Stack trace: $stackTrace');
      processStatusUpdate(
        TaskStatusUpdate(
          task,
          TaskStatus.failed,
          TaskException(exceptionDescription),
        ),
      );
      receivePort.close(); // also ends listener at the end
    });
    final RootIsolateToken? rootIsolateToken = RootIsolateToken.instance;
    if (rootIsolateToken == null) {
      processStatusUpdate(
        TaskStatusUpdate(
          task,
          TaskStatus.failed,
          TaskException('Could not obtain rootIsolateToken'),
        ),
      );
      return;
    }
    try {
      log.finer('${isResume ? "Resuming" : "Starting"} taskId ${task.taskId}');
      await Isolate.spawn(doTask, (
        rootIsolateToken,
        receivePort.sendPort,
      ), onError: errorPort.sendPort);
      final messagesFromIsolate = StreamQueue<dynamic>(receivePort);
      if (!await messagesFromIsolate.hasNext) {
        return; // isolate failed before starting, reported via errorPort
      }
      final sendPort = await messagesFromIsolate.next as SendPort;
      sendPort.send((
        task,
        resumeData,
        isResume,
        requestTimeout,
        proxy,
        bypassTLSCertificateValidation,
        _mtlsConfigs,
        tempFilePath,
        allowResumeOnWeakEtag,
      ));
      if (_isolateSendPorts.keys.contains(task)) {
        // if already registered with null value, cancel immediately
        sendPort.send('cancel');
      }
      // store the isolate's sendPort so we can send it messages for
      // cancellation, and for managing parallel downloads
      _isolateSendPorts[task] = sendPort;
      // listen for messages sent back from the isolate, until 'done'
      // note that the task sent by the isolate may have changed. Therefore, we
      // use updatedTask instead of task from here on
      while (await messagesFromIsolate.hasNext) {
        final message = await messagesFromIsolate.next;
        switch (message) {
          case 'done':
            receivePort.close();

          case (
            'statusUpdate',
            final Task updatedTask,
            final TaskStatus status,
            final TaskException? exception,
            final String? responseBody,
            final Map<String, String>? responseHeaders,
            final int? responseCode,
            final String? mimeType,
            final String? charSet,
          ):
            final taskStatusUpdate = TaskStatusUpdate(
              updatedTask,
              status,
              exception,
              responseBody,
              responseHeaders,
              responseCode,
              mimeType,
              charSet,
            );
            if (updatedTask.group != BaseDownloader.chunkGroup) {
              if (status.isFinalState) {
                _remove(updatedTask);
              }
              processStatusUpdate(taskStatusUpdate);
            } else {
              _parallelTaskSendPort(Chunk.getParentTaskId(updatedTask))
                  ?.send(taskStatusUpdate);
            }

          case (
            'progressUpdate',
            final Task updatedTask,
            final double progress,
            final int expectedFileSize,
            final double downloadSpeed,
            final Duration timeRemaining,
          ):
            final taskProgressUpdate = TaskProgressUpdate(
              updatedTask,
              progress,
              expectedFileSize,
              downloadSpeed,
              timeRemaining,
            );
            if (updatedTask.group != BaseDownloader.chunkGroup) {
              processProgressUpdate(taskProgressUpdate);
            } else {
              _parallelTaskSendPort(Chunk.getParentTaskId(updatedTask))
                  ?.send(taskProgressUpdate);
            }

          case ('taskCanResume', final bool taskCanResume):
            if (task.options?.subTaskOptions == null) {
              setCanResume(task, taskCanResume);
            }

          case (
            'resumeData',
            final String data,
            final int requiredStartByte,
            final String? eTag,
          ):
            final resumeData = ResumeData(task, data, requiredStartByte, eTag);
            if (task.options?.subTaskOptions != null) {
              await _logicalTaskCoordinator.handleSubTaskResumeData(resumeData);
            } else {
              try {
                await setResumeData(resumeData);
              } catch (e) {
                _log.warning('Failed to store resume data: $e');
              }
            }

          // from [ParallelDownloadTask]
          case ('enqueueChild', final DownloadTask childTask):
            await FileDownloader().enqueue(childTask);

          // from [ParallelDownloadTask]
          case ('resumeChild', final Chunk chunk):
            final childTask = chunk.task;
            final resumed =
                (await getResumeData(childTask.taskId) != null &&
                    await FileDownloader().resume(childTask)) ||
                await FileDownloader().enqueue(childTask);
            if (!resumed) {
              await FileDownloader().cancelTaskWithId(task.taskId);
            }

          // from [ParallelDownloadTask]
          case ('cancelTasksWithId', final List<String> taskIds):
            await FileDownloader().cancelTasksWithIds(taskIds);

          // from [ParallelDownloadTask]
          case ('pauseTasks', final List<DownloadTask> tasks):
            for (final chunkTask in tasks) {
              await FileDownloader().pause(chunkTask);
            }

          case ('log', final String logMessage):
            _log.finest(logMessage);

          default:
            _log.warning(
              'Received message with unknown type '
              '$message from Isolate',
            );
        }
      }
    } finally {
      receivePort.close();
      errorPort.close();
      _isolateSendPorts.remove(task);
    }
  }

  // intercept the status and progress updates for tasks that are 'chunks', i.e.
  // part of a [ParallelDownloadTask]. Updates for these tasks are sent to the
  // isolate running the [ParallelDownloadTask] instead

  @override
  void processStatusUpdate(TaskStatusUpdate update) {
    if (update.task.options?.subTaskOptions != null) {
      unawaited(_logicalTaskCoordinator.handleSubTaskStatusUpdate(update));
      return;
    }
    // Regular update if task's group is not chunkGroup
    if (update.task.group != FileDownloader.chunkGroup) {
      if (!handlesRetriesNatively &&
          update.status == TaskStatus.failed &&
          update.task.options?.retryConfig != null &&
          update.task.retries > 0) {
        unawaited(() async {
          final willRetry = await willRetryTask(update.task);
          super.processStatusUpdate(update);
          if (!willRetry) {
            _onTaskFinalStatus(
              update.task.taskId,
              update.status,
              group: update.task.group,
            );
          }
        }());
        return;
      }
      final willRetry =
          !handlesRetriesNatively &&
          update.status == TaskStatus.failed &&
          update.task.retriesRemaining > 0;
      super.processStatusUpdate(update);
      if (update.status.isFinalState && !willRetry) {
        _onTaskFinalStatus(
          update.task.taskId,
          update.status,
          group: update.task.group,
        );
      }
      return;
    }
    // If chunkGroup, send update to task's parent isolate.
    // The task's metadata contains taskId of parent
    _parallelTaskSendPort(Chunk.getParentTaskId(update.task))?.send(update);
  }

  @override
  void processProgressUpdate(TaskProgressUpdate update) {
    if (_logicalTaskCoordinator.handleSubTaskProgressUpdate(update)) {
      return;
    }
    // Regular update if task's group is not chunkGroup
    if (update.task.group != FileDownloader.chunkGroup) {
      return super.processProgressUpdate(update);
    }
    // If chunkGroup, send update to task's parent isolate.
    // The task's metadata contains taskId of parent
    _parallelTaskSendPort(Chunk.getParentTaskId(update.task))?.send(update);
  }

  /// Return the [SendPort] for the [ParallelDownloadTask] represented by [taskId]
  /// or null if not a [ParallelDownloadTask] or not found
  SendPort? _parallelTaskSendPort(String taskId) => _isolateSendPorts.entries
      .firstWhereOrNull(
        (entry) =>
            entry.key is ParallelDownloadTask && entry.key.taskId == taskId,
      )
      ?.value;

  @override
  Future<int> reset(String group) async {
    final dependentEntries = _dependentTasks.values
        .where(
          (entry) =>
              entry.task.group == group &&
              entry.task.options?.subTaskOptions == null,
        )
        .toList(growable: false);
    for (final entry in dependentEntries) {
      _dependentTasks.remove(entry.task.taskId);
    }
    for (final entry in dependentEntries) {
      processStatusUpdate(TaskStatusUpdate(entry.task, TaskStatus.canceled));
    }
    final retryAndPausedTaskCount = await super.reset(group);
    final logicalCount = await _logicalTaskCoordinator.reset(group);
    final scheduledIds = _scheduledTasks.values
        .map((entry) => entry.$1)
        .where(
          (task) => task.group == group && task.options?.subTaskOptions == null,
        )
        .map((task) => task.taskId);
    final inQueueIds = _queue.unorderedElements
        .where(
          (task) => task.group == group && task.options?.subTaskOptions == null,
        )
        .map((task) => task.taskId);
    final runningIds = _running
        .where(
          (task) => task.group == group && task.options?.subTaskOptions == null,
        )
        .map((task) => task.taskId);
    final taskIds = [...scheduledIds, ...inQueueIds, ...runningIds];
    if (taskIds.isNotEmpty) {
      await cancelTasksWithIds(taskIds);
    }
    _recentCompletions.removeWhere((_, entry) => entry.$3 == group);
    return dependentEntries.length +
        retryAndPausedTaskCount +
        logicalCount +
        taskIds.length;
  }

  @override
  Future<List<Task>> allTasks(
    String group,
    bool includeTasksWaitingToRetry,
    allGroups,
  ) async {
    _maybePurgeExpiredDependents();
    final retryAndPausedTasks = await super.allTasks(
      group,
      includeTasksWaitingToRetry,
      allGroups,
    );
    final logicalTasks = _logicalTaskCoordinator.allTasks(
      group: allGroups ? null : group,
    );
    final logicalIds = logicalTasks.map((t) => t.taskId).toSet();
    final filteredSuperTasks = retryAndPausedTasks.where(
      (task) =>
          task.options?.subTaskOptions == null &&
          !logicalIds.contains(task.taskId),
    );
    if (allGroups) {
      return [
        ...filteredSuperTasks,
        ...logicalTasks,
        ..._dependentTasks.values
            .map((entry) => entry.task)
            .where((task) => task.options?.subTaskOptions == null),
        ..._scheduledTasks.values
            .map((entry) => entry.$1)
            .where((task) => task.options?.subTaskOptions == null),
        ..._queue.unorderedElements.where(
          (task) => task.options?.subTaskOptions == null,
        ),
        ..._running.where((task) => task.options?.subTaskOptions == null),
      ];
    }
    final dependent = _dependentTasks.values
        .map((entry) => entry.task)
        .where(
          (task) => task.group == group && task.options?.subTaskOptions == null,
        );
    final scheduled = _scheduledTasks.values
        .map((entry) => entry.$1)
        .where(
          (task) => task.group == group && task.options?.subTaskOptions == null,
        );
    final inQueue = _queue.unorderedElements.where(
      (task) => task.group == group && task.options?.subTaskOptions == null,
    );
    final running = _running.where(
      (task) => task.group == group && task.options?.subTaskOptions == null,
    );
    return [
      ...filteredSuperTasks,
      ...logicalTasks,
      ...dependent,
      ...scheduled,
      ...inQueue,
      ...running,
    ];
  }

  /// Cancels ongoing platform tasks whose taskId is in the list provided
  ///
  /// Returns true if all cancellations were successful
  @override
  Future<bool> cancelPlatformTasksWithIds(List<String> taskIds) async {
    final remainingTaskIds = <String>[];
    for (final id in taskIds) {
      final depEntry = _dependentTasks.remove(id);
      if (depEntry != null) {
        processStatusUpdate(
          TaskStatusUpdate(depEntry.task, TaskStatus.canceled),
        );
      } else {
        remainingTaskIds.add(id);
      }
    }
    final logicalIds = remainingTaskIds
        .where(_logicalTaskCoordinator.hasTask)
        .toList(growable: false);
    final regularIds = remainingTaskIds
        .where((id) => !_logicalTaskCoordinator.hasTask(id))
        .toList(growable: false);
    var allCanceled = true;
    for (final id in logicalIds) {
      if (!await _logicalTaskCoordinator.cancel(id)) {
        allCanceled = false;
      }
    }
    if (regularIds.isEmpty) {
      return allCanceled;
    }
    for (final id in regularIds) {
      final scheduled = _scheduledTasks.remove(id);
      if (scheduled != null) {
        scheduled.$2.cancel();
        processStatusUpdate(
          TaskStatusUpdate(scheduled.$1, TaskStatus.canceled),
        );
      }
    }
    final inQueue = _queue.unorderedElements
        .where((task) => regularIds.contains(task.taskId))
        .toList(growable: false);
    for (final task in inQueue) {
      processStatusUpdate(TaskStatusUpdate(task, TaskStatus.canceled));
      _remove(task);
    }
    final running = _running.where((task) => regularIds.contains(task.taskId));
    for (final task in running) {
      final sendPort = _isolateSendPorts[task];
      if (sendPort != null) {
        sendPort.send('cancel');
        _isolateSendPorts.remove(task);
      } else {
        // register task for cancellation even if sendPort does not yet exist:
        // this will lead to immediate cancellation when the Isolate starts
        _isolateSendPorts[task] = null;
      }
    }
    return allCanceled;
  }

  @override
  Future<Task?> taskForId(String taskId) async {
    _maybePurgeExpiredDependents();
    final dependentTask = _dependentTasks[taskId]?.task;
    if (dependentTask != null &&
        dependentTask.options?.subTaskOptions == null) {
      return dependentTask;
    }
    final logicalTask = _logicalTaskCoordinator.taskForId(taskId);
    if (logicalTask != null) {
      return logicalTask;
    }
    final scheduledTask = _scheduledTasks[taskId]?.$1;
    if (scheduledTask != null &&
        scheduledTask.options?.subTaskOptions == null) {
      return scheduledTask;
    }
    final task = await super.taskForId(taskId);
    if (task != null && task.options?.subTaskOptions == null) {
      return task;
    }
    try {
      return _running
          .where(
            (task) =>
                task.taskId == taskId && task.options?.subTaskOptions == null,
          )
          .first;
    } on StateError {
      try {
        return _queue.unorderedElements
            .where(
              (task) =>
                  task.taskId == taskId && task.options?.subTaskOptions == null,
            )
            .first;
      } on StateError {
        return null;
      }
    }
  }

  @override
  Future<bool> pause(Task task) async {
    final dependentEntry = _dependentTasks[task.taskId];
    if (dependentEntry != null) {
      final depTask = dependentEntry.task;
      if (depTask is DownloadTask &&
          depTask.allowPause &&
          depTask.post == null) {
        _dependentTasks.remove(task.taskId);
        await setResumeData(ResumeData(depTask, ''));
        processStatusUpdate(TaskStatusUpdate(depTask, TaskStatus.paused));
        return true;
      }
      return false;
    }
    if (task is LogicalTask) {
      if (_scheduledTasks.containsKey(task.taskId)) {
        return false;
      }
      return _logicalTaskCoordinator.pause(task.taskId);
    }
    final scheduledEntry = _scheduledTasks[task.taskId];
    if (scheduledEntry != null) {
      final scheduledTask = scheduledEntry.$1;
      if (scheduledTask is DownloadTask &&
          scheduledTask.allowPause &&
          scheduledTask.post == null) {
        _scheduledTasks.remove(task.taskId)?.$2.cancel();
        await setResumeData(ResumeData(scheduledTask, ''));
        processStatusUpdate(TaskStatusUpdate(scheduledTask, TaskStatus.paused));
        return true;
      }
      return false;
    }
    final sendPort = _isolateSendPorts[task];
    if (sendPort != null) {
      sendPort.send('pause');
      return true;
    }
    if (task is DownloadTask && task.allowPause && task.post == null) {
      final queued = _queue.unorderedElements
          .where((e) => e.taskId == task.taskId)
          .firstOrNull;
      if (queued != null && _queue.remove(queued)) {
        _resume.remove(queued);
        await setResumeData(ResumeData(queued, ''));
        processStatusUpdate(TaskStatusUpdate(queued, TaskStatus.paused));
        return true;
      }
    }
    return false;
  }

  @override
  Future<List<bool>> pauseTaskList(Iterable<Task> tasksToPause) async {
    final pauseCalls = tasksToPause.map((task) => pause(task));
    return Future.wait(pauseCalls);
  }

  @override
  Future<bool> resume(Task task) async {
    if (await super.resume(task)) {
      task = awaitTasks.containsKey(task)
          ? awaitTasks.keys.firstWhere(
              (awaitTask) => awaitTask.taskId == task.taskId,
            )
          : task;
      if (task is LogicalTask) {
        return _logicalTaskCoordinator.resume(task);
      }
      _resume.add(task);
      return enqueue(task);
    }
    return false;
  }

  @override
  Future<Map<String, String>> popUndeliveredData(Undelivered dataType) =>
      Future.value({});

  @override
  Future<String?> moveToSharedStorage(
    String filePath,
    SharedStorage destination,
    String directory,
    String? mimeType, {
    bool asUriString = false,
  }) async {
    final fileUri = Uri.tryParse(filePath);
    if (fileUri case Uri(scheme: 'file')) {
      filePath = fileUri.toFilePath(
        windows: defaultTargetPlatform == TargetPlatform.windows,
      );
    }
    final destDirectoryPath = await getDestinationDirectoryPath(
      destination,
      directory,
    );
    if (destDirectoryPath == null) {
      return null;
    }
    if (!await Directory(destDirectoryPath).exists()) {
      await Directory(destDirectoryPath).create(recursive: true);
    }
    final fileName = path.basename(filePath);
    final destFilePath = path.join(destDirectoryPath, fileName);
    try {
      await File(filePath).rename(destFilePath);
    } on FileSystemException catch (e) {
      // rename fails across volumes (e.g. EXDEV), so fall back to copy + delete
      _log.fine('Could not rename $filePath ($e), trying copy and delete');
      try {
        await File(filePath).copy(destFilePath);
      } on FileSystemException catch (e) {
        _log.warning('Error moving $filePath to shared storage: $e');
        return null;
      }
      try {
        await File(filePath).delete();
      } on FileSystemException catch (e) {
        _log.warning('Could not delete $filePath after copying: $e');
      }
    }
    return asUriString ? Uri.file(destFilePath).toString() : destFilePath;
  }

  @override
  Future<String?> pathInSharedStorage(
    String filePath,
    SharedStorage destination,
    String directory, {
    bool asUriString = false,
  }) async {
    final destDirectoryPath = await getDestinationDirectoryPath(
      destination,
      directory,
    );
    if (destDirectoryPath == null) {
      return null;
    }
    final fileName = path.basename(filePath);
    final destFilePath = path.join(destDirectoryPath, fileName);
    return asUriString ? Uri.file(destFilePath).toString() : destFilePath;
  }

  /// Returns the path of the destination directory in shared storage, or null
  ///
  /// Only the .Downloads directory is supported on desktop.
  /// The [directory] is appended to the base Downloads directory.
  /// The directory at the returned path is not guaranteed to exist.
  Future<String?> getDestinationDirectoryPath(
    SharedStorage destination,
    String directory,
  ) async {
    if (destination != SharedStorage.downloads) {
      _log.finer('Desktop only supports .downloads destination');
      return null;
    }
    final downloadsDirectory = await getDownloadsDirectory();
    if (downloadsDirectory == null) {
      _log.warning('Could not obtain downloads directory');
      return null;
    }
    // remove leading and trailing slashes/backslashes from [directory]
    final cleanDirectory = directory
        .replaceFirst(RegExp(r'^[/\\]+'), '')
        .replaceFirst(RegExp(r'[/\\]+$'), '');
    if (cleanDirectory.isEmpty) {
      return downloadsDirectory.path;
    }
    if (RegExp(r'^[a-zA-Z]:').hasMatch(cleanDirectory) ||
        cleanDirectory.split(RegExp(r'[/\\]+')).contains('..')) {
      _log.warning('Invalid shared storage subdirectory rejected: $directory');
      return null;
    }
    final resolvedPath = path.join(downloadsDirectory.path, cleanDirectory);
    if (!isDirectoryWithinOrEqual(resolvedPath, downloadsDirectory.path)) {
      _log.warning(
        'Shared storage subdirectory escapes downloads directory: $directory',
      );
      return null;
    }
    return resolvedPath;
  }

  static const _blockedExecutableExtensions = {
    '.exe',
    '.bat',
    '.cmd',
    '.com',
    '.scr',
    '.pif',
    '.msi',
    '.msp',
    '.hta',
    '.vbs',
    '.vbe',
    '.jse',
    '.wsf',
    '.wsh',
    '.ps1',
    '.lnk',
    '.reg',
    '.command',
    '.workflow',
  };

  /// Optional test hook overriding OS launcher invocation in [openFile].
  @visibleForTesting
  static Future<bool> Function(TargetPlatform platform, String resolvedPath)?
  openFileLauncherForTesting;

  /// Returns `true` if [filePath] has a dangerous executable or script extension
  /// that should not be launched automatically via [openFile].
  @visibleForTesting
  static bool isBlockedExecutablePath(String filePath) =>
      _blockedExecutableExtensions.contains(
        path.extension(filePath).toLowerCase(),
      );

  @override
  Future<bool> openFile(Task? task, String? filePath, String? mimeType) async {
    filePath ??= await task!.filePath();
    if (filePath.isEmpty) {
      return false;
    }
    final resolvedPath = path.normalize(File(filePath).absolute.path);
    if (!await File(resolvedPath).exists()) {
      _log.fine('File to open does not exist: $resolvedPath');
      return false;
    }
    if (isBlockedExecutablePath(resolvedPath)) {
      _log.warning(
        'Refusing to open potentially dangerous executable file: $resolvedPath',
      );
      return false;
    }
    if (openFileLauncherForTesting != null) {
      return openFileLauncherForTesting!(defaultTargetPlatform, resolvedPath);
    }
    return switch (defaultTargetPlatform) {
      TargetPlatform.linux => _runOpenProcess('xdg-open', resolvedPath),
      TargetPlatform.macOS => _runOpenProcess('open', resolvedPath),
      TargetPlatform.windows => Future.value(
        _shellExecuteWindows(resolvedPath),
      ),
      _ => throw UnsupportedError(
        'Unsupported desktop platform: $defaultTargetPlatform',
      ),
    };
  }

  Future<bool> _runOpenProcess(String executable, String resolvedPath) async {
    final result = await Process.run(executable, [resolvedPath]);
    if (result.exitCode != 0) {
      _log.fine(
        'openFile command $executable returned exit code ${result.exitCode}',
      );
    }
    return result.exitCode == 0;
  }

  static bool _shellExecuteWindows(String resolvedPath) {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final shell32 = DynamicLibrary.open('shell32.dll');
    final localAlloc = kernel32
        .lookupFunction<_LocalAllocNative, _LocalAllocDart>('LocalAlloc');
    final localFree = kernel32.lookupFunction<_LocalFreeNative, _LocalFreeDart>(
      'LocalFree',
    );
    final shellExecuteW = shell32
        .lookupFunction<_ShellExecuteWNative, _ShellExecuteWDart>(
          'ShellExecuteW',
        );
    final opPtr = _toUtf16Win32('open', localAlloc);
    final filePtr = _toUtf16Win32(resolvedPath, localAlloc);
    try {
      final code = shellExecuteW(0, opPtr, filePtr, nullptr, nullptr, 1);
      if (code <= 32) {
        _log.fine('ShellExecuteW returned error code $code for $resolvedPath');
      }
      return code > 32;
    } finally {
      localFree(opPtr.cast());
      localFree(filePtr.cast());
    }
  }

  static Pointer<Uint16> _toUtf16Win32(
    String value,
    _LocalAllocDart localAlloc,
  ) {
    final units = value.codeUnits;
    // LPTR = 0x0040 allocates fixed zero-initialized memory
    final ptr = localAlloc(0x0040, (units.length + 1) * 2).cast<Uint16>();
    if (ptr == nullptr) {
      throw StateError('LocalAlloc failed allocating UTF-16 buffer');
    }
    ptr.asTypedList(units.length + 1)
      ..setAll(0, units)
      ..[units.length] = 0;
    return ptr;
  }

  @override
  Future<Duration> getTaskTimeout() => Future.value(const Duration(days: 1));

  @override
  Future<void> setForceFailPostOnBackgroundChannel(bool value) {
    throw UnimplementedError();
  }

  @override
  Future<String> testSuggestedFilename(
    DownloadTask task,
    String contentDisposition,
  ) async {
    final h = contentDisposition.isNotEmpty
        ? {'Content-disposition': contentDisposition}
        : <String, String>{};
    final t = await taskWithSuggestedFilename(task, h, false);
    return t.filename;
  }

  @override
  dynamic platformConfig({
    dynamic globalConfig,
    dynamic androidConfig,
    dynamic iOSConfig,
    dynamic desktopConfig,
  }) => desktopConfig;

  @override
  Future<(String, String)> configureItem((String, dynamic) configItem) async {
    switch (configItem) {
      case (Config.requestTimeout, final Duration? duration):
        requestTimeout = duration;

      case (Config.proxy, (final String address, final int port)):
        proxy = {'address': address, 'port': port};

      case (Config.proxy, false):
        proxy = {};

      case (Config.bypassTLSCertificateValidation, final bool bypass):
        bypassTLSCertificateValidation = bypass;

      case (Config.mTLS, final MTLSConfig config):
        mtlsConfig = config;

      case (Config.mTLS, false):
      case (Config.mTLS, null):
        resetMtlsConfig();

      case (
        Config.holdingQueue,
        (
          final int? maxConcurrentParam,
          final int? maxConcurrentByHostParam,
          final int? maxConcurrentByGroupParam,
        ),
      ):
        maxConcurrent = maxConcurrentParam ?? 10;
        maxConcurrentByHost = maxConcurrentByHostParam ?? unlimited;
        maxConcurrentByGroup = maxConcurrentByGroupParam ?? unlimited;
        _advanceQueue();

      case (Config.holdingQueue, Config.never):
      case (Config.holdingQueue, false):
        maxConcurrent = unlimited;
        maxConcurrentByHost = unlimited;
        maxConcurrentByGroup = unlimited;
        _advanceQueue();

      case (Config.skipExistingFiles, final int value):
        _skipExistingFiles = value;

      case (Config.skipExistingFiles, Config.never):
      case (Config.skipExistingFiles, false):
        _skipExistingFiles = -1;

      case (Config.skipExistingFiles, Config.always):
      case (Config.skipExistingFiles, true):
        _skipExistingFiles = 0;

      case (Config.tempFilePath, final String path):
        tempFilePath = (path.isNotEmpty && path != Config.never) ? path : null;

      case (Config.tempFilePath, null):
      case (Config.tempFilePath, false):
        tempFilePath = null;

      case (Config.allowResumeOnWeakEtag, final bool allow):
        allowResumeOnWeakEtag = allow;

      case (Config.allowResumeOnWeakEtag, final String whenTo):
        assert(
          [Config.never, Config.always].contains(whenTo),
          '${Config.allowResumeOnWeakEtag} expects one of ${[Config.never, Config.always]}',
        );
        allowResumeOnWeakEtag = whenTo == Config.always;

      default:
        return (
          configItem.$1,
          'not implemented',
        ); // this method did not process this configItem
    }
    return (configItem.$1, ''); // normal result
  }

  /// Sets requestTimeout and recreates HttpClient
  static set requestTimeout(Duration? value) {
    _requestTimeout = value;
    _recreateClient();
  }

  static Duration? get requestTimeout => _requestTimeout;

  /// Sets proxy and recreates HttpClient
  ///
  /// Value must be dict containing 'address' and 'port'
  /// or empty for no proxy
  static set proxy(Map<String, dynamic> value) {
    _proxy = value;
    _recreateClient();
  }

  static Map<String, dynamic> get proxy => _proxy;

  /// Set or resets bypass for TLS certificate validation
  static set bypassTLSCertificateValidation(bool value) {
    _bypassTLSCertificateValidation = value;
    _recreateClient();
  }

  static bool get bypassTLSCertificateValidation =>
      _bypassTLSCertificateValidation;

  /// Set or reset an [MTLSConfig]
  static set mtlsConfig(MTLSConfig? config) {
    if (config == null || config.isReset) {
      resetMtlsConfig(config?.host);
    } else {
      final configHost = config.host?.toLowerCase();
      _mtlsConfigs.removeWhere((c) => c.host?.toLowerCase() == configHost);
      _mtlsConfigs.add(config);
      _recreateClient();
    }
  }

  /// Resets mTLS configuration for [host] or all hosts if [host] is null
  static void resetMtlsConfig([String? host]) {
    if (host == null) {
      _mtlsConfigs.clear();
    } else {
      final normHost = host.toLowerCase();
      _mtlsConfigs.removeWhere((c) => c.host?.toLowerCase() == normHost);
    }
    _recreateClient();
  }

  /// Returns active mTLS configurations
  static List<MTLSConfig> get mtlsConfigs => List.unmodifiable(_mtlsConfigs);

  /// Sets all mTLS configurations
  static set mtlsConfigs(List<MTLSConfig> configs) {
    _mtlsConfigs = List.from(configs);
    _recreateClient();
  }

  /// Set the HTTP Client to use, with the given parameters
  ///
  /// This is a convenience method, bundling the [requestTimeout],
  /// [proxy], [bypassTLSCertificateValidation] and [mtlsConfigs]
  static void setHttpClient(
    Duration? requestTimeout,
    Map<String, dynamic> proxy,
    bool bypassTLSCertificateValidation, [
    List<MTLSConfig>? mtlsConfigs,
  ]) {
    _requestTimeout = requestTimeout;
    _proxy = proxy;
    _bypassTLSCertificateValidation = bypassTLSCertificateValidation;
    if (mtlsConfigs != null) {
      _mtlsConfigs = List.from(mtlsConfigs);
    }
    _recreateClient();
  }

  /// Returns an [http.Client] configured for the given [url].
  static http.Client httpClientForUrl(String? url) {
    final host = url != null ? Uri.tryParse(url)?.host : null;
    return httpClientForHost(host);
  }

  static MTLSConfig? _matchMtlsConfig(String? host) {
    if (_mtlsConfigs.isEmpty) {
      return null;
    }
    final normHost = host?.toLowerCase();
    return (normHost != null
            ? _mtlsConfigs.firstWhereOrNull(
                (c) => c.host?.toLowerCase() == normHost && c.hasCredentials,
              )
            : null) ??
        _mtlsConfigs.firstWhereOrNull(
          (c) => c.host == null && c.hasCredentials,
        );
  }

  static http.Client _rawClientForHost(String? host) {
    final matchedConfig = _matchMtlsConfig(host);
    if (matchedConfig == null) {
      return _defaultRawClient ??= _createRawIoClient(null);
    }
    final cacheKey = matchedConfig.host?.toLowerCase() ?? '*';
    return _rawClientsCache.putIfAbsent(
      cacheKey,
      () => _createRawIoClient(matchedConfig),
    );
  }

  /// Returns an [http.Client] configured for the given [host].
  static http.Client httpClientForHost(String? host) {
    final matchedConfig = _matchMtlsConfig(host);
    if (matchedConfig == null) {
      return _defaultClient ??= _RedirectClient(
        _rawClientForHost(null),
        _rawClientForHost,
      );
    }

    final cacheKey = matchedConfig.host?.toLowerCase() ?? '*';
    return _clientsCache.putIfAbsent(
      cacheKey,
      () => _RedirectClient(_rawClientForHost(host), _rawClientForHost),
    );
  }

  static const defaultMaxRedirects = 10;

  /// Default HTTP client getter for backward compatibility
  static http.Client get httpClient => httpClientForHost(null);

  /// Sets the default HTTP client (primarily for testing)
  static set httpClient(http.Client client) {
    _defaultClient = client is _RedirectClient
        ? client
        : _RedirectClient(client);
  }

  static String? _validatedProxyDirective(Map<String, dynamic> proxyConfig) {
    if (proxyConfig.isEmpty) {
      return null;
    }
    final address = proxyConfig['address'];
    final rawPort = proxyConfig['port'];
    final port = switch (rawPort) {
      final int p => p,
      final String s => int.tryParse(s),
      _ => null,
    };
    if (address is! String ||
        address.isEmpty ||
        RegExp(r'[\s;\x00-\x1F\x7F]').hasMatch(address) ||
        port == null ||
        port < 1 ||
        port > 65535) {
      throw ArgumentError('Invalid proxy configuration: $proxyConfig');
    }
    return 'PROXY $address:$port';
  }

  static http.Client _createRawIoClient(MTLSConfig? mtlsConfig) {
    SecurityContext? securityContext;
    if (mtlsConfig != null && mtlsConfig.hasCredentials) {
      _log.finest(
        'Creating HTTP client with mTLS configuration for host: ${mtlsConfig.host ?? "all hosts"}',
      );
      securityContext = SecurityContext(
        withTrustedRoots: mtlsConfig.withTrustedRoots,
      );
      mtlsConfig.applyToSecurityContext(securityContext);
    }
    final proxyDirective = _validatedProxyDirective(proxy);
    final client = HttpClient(context: securityContext);
    client.connectionTimeout = requestTimeout;
    client.findProxy = proxyDirective != null ? (_) => proxyDirective : null;
    client.badCertificateCallback =
        bypassTLSCertificateValidation && !kReleaseMode
        ? (X509Certificate cert, String host, int port) => true
        : null;
    return IOClient(client);
  }

  /// Closes all cached HTTP clients without creating any new ones
  static void closeHttpClients() {
    for (final client in _clientsCache.values) {
      client.close();
    }
    _clientsCache.clear();
    _defaultClient?.close();
    _defaultClient = null;
    for (final rawClient in _rawClientsCache.values) {
      rawClient.close();
    }
    _rawClientsCache.clear();
    _defaultRawClient?.close();
    _defaultRawClient = null;
  }

  /// Recreates the HTTP client instances used for Requests and isolate downloads/uploads
  static void _recreateClient() {
    closeHttpClients();
    if (bypassTLSCertificateValidation) {
      if (kReleaseMode) {
        throw ArgumentError(
          'You cannot bypass certificate validation in release mode',
        );
      } else {
        _log.warning(
          'TLS certificate validation is bypassed. This is insecure and cannot be '
          'done in release mode',
        );
      }
    }
    _log.finest(
      'Using HTTP client with requestTimeout $_requestTimeout, proxy $_proxy, TLSCertificateBypass = $bypassTLSCertificateValidation, mTLS configs = ${_mtlsConfigs.length}',
    );
  }

  @override
  void destroy() {
    super.destroy();
    _logicalTaskCoordinator.clear();
    _queue.clear();
    _running.clear();
    _isolateSendPorts.clear();
    _subTaskResumeData.clear();
  }

  /// Remove all references to [task]
  void _remove(Task task) {
    _queue.remove(task);
    _running.remove(task);
    _isolateSendPorts.remove(task);
  }
}

/// The default maximum number of redirects to follow for HTTP requests (10).
///
/// On Desktop platforms (macOS, Windows, Linux) and for [FileDownloader.request],
/// up to 10 redirects are followed. Mobile platforms follow their native defaults
/// (iOS allows up to 16, Android allows up to 20).
const defaultMaxRedirects = DesktopDownloader.defaultMaxRedirects;

/// Wrapper around [http.Client] that intercepts HTTP redirects manually to:
/// - Enforce `http`/`https` URL schemes,
/// - Raise [http.BaseRequest.maxRedirects] to [defaultMaxRedirects] when left at
///   the Dart default of 5,
/// - Refuse `https` -> `http` plaintext scheme downgrades,
/// - Strip `Authorization`, `Cookie`, and custom authentication headers on
///   cross-origin redirects, and
/// - Re-select the destination host's configured client so host-scoped mTLS
///   client certificates are never presented to cross-host redirect targets.
final class _RedirectClient(
  final http.Client _inner, [
  final http.Client Function(String? host)? _hostClientResolver,
]) extends http.BaseClient {
  static bool _isRedirectStatus(int statusCode) => switch (statusCode) {
    301 || 302 || 303 || 307 || 308 => true,
    _ => false,
  };

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!isValidHttpUri(request.url)) {
      throw http.ClientException(
        'Invalid or unsupported URL scheme: ${request.url.scheme}',
        request.url,
      );
    }
    final effectiveMaxRedirects = request.maxRedirects == 5
        ? defaultMaxRedirects
        : request.maxRedirects;
    if (!request.followRedirects) {
      request.followRedirects = false;
      return _inner.send(request);
    }

    final initialHost = request.url.host.toLowerCase();
    var currentUri = request.url;
    var currentMethod = request.method;
    var currentHeaders = Map<String, String>.from(request.headers);
    var redirects = 0;

    if (request is! http.Request) {
      request.followRedirects = false;
      final firstResponse = await _inner.send(request);
      final location = firstResponse.headers['location'];
      final canFollowAsGet = switch (firstResponse.statusCode) {
        301 || 302 => currentMethod.toUpperCase() == 'POST',
        303 => true,
        _ => false,
      };
      if (!canFollowAsGet || location == null || location.isEmpty) {
        return firstResponse;
      }
      final nextUri = currentUri.resolve(location);
      if (!isValidHttpUri(nextUri)) {
        await firstResponse.stream.drain<void>();
        throw http.ClientException(
          'Redirect to invalid or unsupported URL scheme: ${nextUri.scheme}',
          nextUri,
        );
      }
      if (currentUri.scheme.toLowerCase() == 'https' &&
          nextUri.scheme.toLowerCase() == 'http') {
        await firstResponse.stream.drain<void>();
        throw http.ClientException(
          'Refusing HTTPS to HTTP downgrade redirect',
          currentUri,
        );
      }
      redirects++;
      if (redirects > effectiveMaxRedirects) {
        await firstResponse.stream.drain<void>();
        throw http.ClientException('Redirect limit exceeded', currentUri);
      }
      await firstResponse.stream.drain<void>();
      if (currentMethod.toUpperCase() != 'HEAD') {
        currentMethod = 'GET';
      }
      currentHeaders.removeWhere(
        (k, _) => switch (k.toLowerCase()) {
          'content-length' ||
          'content-type' ||
          'content-encoding' ||
          'transfer-encoding' => true,
          _ => false,
        },
      );
      if (!isSameOrigin(currentUri, nextUri)) {
        currentHeaders = filterCrossOriginRedirectHeaders(currentHeaders);
      }
      currentUri = nextUri;
    }

    var currentBodyBytes = request is http.Request
        ? request.bodyBytes
        : const <int>[];

    while (true) {
      final hopRequest = http.Request(currentMethod, currentUri)
        ..followRedirects = false
        ..persistentConnection = request.persistentConnection;
      if (currentBodyBytes.isNotEmpty) {
        hopRequest.bodyBytes = currentBodyBytes;
      }
      for (final entry in currentHeaders.entries) {
        if (entry.key.toLowerCase() != 'content-length') {
          hopRequest.headers[entry.key] = entry.value;
        }
      }

      final hopClient =
          (_hostClientResolver != null &&
              currentUri.host.toLowerCase() != initialHost)
          ? _hostClientResolver(currentUri.host)
          : _inner;
      final response = await hopClient.send(hopRequest);

      if (!_isRedirectStatus(response.statusCode)) {
        return response;
      }
      final location = response.headers['location'];
      if (location == null || location.isEmpty) {
        return response;
      }
      final nextUri = currentUri.resolve(location);
      if (!isValidHttpUri(nextUri)) {
        await response.stream.drain<void>();
        throw http.ClientException(
          'Redirect to invalid or unsupported URL scheme: ${nextUri.scheme}',
          nextUri,
        );
      }
      if (currentUri.scheme.toLowerCase() == 'https' &&
          nextUri.scheme.toLowerCase() == 'http') {
        await response.stream.drain<void>();
        throw http.ClientException(
          'Refusing HTTPS to HTTP downgrade redirect',
          currentUri,
        );
      }
      redirects++;
      if (redirects > effectiveMaxRedirects) {
        await response.stream.drain<void>();
        throw http.ClientException('Redirect limit exceeded', currentUri);
      }
      await response.stream.drain<void>();

      final upperMethod = currentMethod.toUpperCase();
      final convertToGet = switch (response.statusCode) {
        303 => upperMethod != 'GET' && upperMethod != 'HEAD',
        301 || 302 => upperMethod == 'POST',
        _ => false,
      };
      if (convertToGet) {
        currentMethod = 'GET';
        currentBodyBytes = const <int>[];
        currentHeaders.removeWhere(
          (k, _) => switch (k.toLowerCase()) {
            'content-length' ||
            'content-type' ||
            'content-encoding' ||
            'transfer-encoding' => true,
            _ => false,
          },
        );
      }
      if (!isSameOrigin(currentUri, nextUri)) {
        currentHeaders = filterCrossOriginRedirectHeaders(currentHeaders);
      }
      currentUri = nextUri;
    }
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}

typedef _LocalAllocNative = Pointer<Void> Function(
  Uint32 uFlags,
  IntPtr uBytes,
);
typedef _LocalAllocDart = Pointer<Void> Function(int uFlags, int uBytes);
typedef _LocalFreeNative = Pointer<Void> Function(Pointer<Void> hMem);
typedef _LocalFreeDart = Pointer<Void> Function(Pointer<Void> hMem);
typedef _ShellExecuteWNative = IntPtr Function(
  IntPtr hwnd,
  Pointer<Uint16> lpOperation,
  Pointer<Uint16> lpFile,
  Pointer<Uint16> lpParameters,
  Pointer<Uint16> lpDirectory,
  Int32 nShowCmd,
);
typedef _ShellExecuteWDart = int Function(
  int hwnd,
  Pointer<Uint16> lpOperation,
  Pointer<Uint16> lpFile,
  Pointer<Uint16> lpParameters,
  Pointer<Uint16> lpDirectory,
  int nShowCmd,
);
