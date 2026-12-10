import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/callback_task.dart';
import 'package:background_downloader/src/desktop/desktop_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final class _InMemoryStorage implements PersistentStorage {
  final Map<String, TaskRecord> _records = {};
  final Map<String, Task> _paused = {};
  final Map<String, ResumeData> _resumeData = {};

  @override
  (String, int) get currentDatabaseVersion => ('InMemory', 1);

  @override
  Future<void> initialize() async {}

  @override
  Future<void> removePausedTask(String? taskId) async {
    if (taskId == null) {
      _paused.clear();
    } else {
      _paused.remove(taskId);
    }
  }

  @override
  Future<void> removeResumeData(String? taskId) async {
    if (taskId == null) {
      _resumeData.clear();
    } else {
      _resumeData.remove(taskId);
    }
  }

  @override
  Future<void> removeTaskRecord(String? taskId) async {
    if (taskId == null) {
      _records.clear();
    } else {
      _records.remove(taskId);
    }
  }

  @override
  Future<List<Task>> retrieveAllPausedTasks() async =>
      _paused.values.toList(growable: false);

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async =>
      _resumeData.values.toList(growable: false);

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() async =>
      _records.values.toList(growable: false);

  @override
  Future<Task?> retrievePausedTask(String taskId) async => _paused[taskId];

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async =>
      _resumeData[taskId];

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) async =>
      _records[taskId];

  @override
  Future<void> storePausedTask(Task task) async {
    _paused[task.taskId] = task;
  }

  @override
  Future<void> storeResumeData(ResumeData resumeData) async {
    _resumeData[resumeData.taskId] = resumeData;
  }

  @override
  Future<void> storeTaskRecord(TaskRecord record) async {
    _records[record.taskId] = record;
  }

  @override
  Future<(String, int)> get storedDatabaseVersion async =>
      currentDatabaseVersion;
}

final List<String> _executedCallbacks = <String>[];

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _dependentCallback(LogicalTaskContext context) async {
  final label = CallbackTask.dataOf(context)['label'] as String? ?? 'unknown';
  _executedCallbacks.add(label);
  return null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late HttpServer server;
  late String baseUrl;
  final Map<String, Completer<void>> gates = <String, Completer<void>>{};

  Future<void> handleRequest(HttpRequest request) async {
    final path = request.uri.path;
    switch (path) {
      case '/ok':
        final bytes = utf8.encode('ok payload');
        request.response.statusCode = HttpStatus.ok;
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
        await request.response.close();
      case '/slow':
        final gateKey = request.uri.queryParameters['gate'] ?? 'default';
        final gate = gates[gateKey];
        if (gate != null) {
          await gate.future;
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
        final bytes = utf8.encode('slow payload $gateKey');
        request.response.statusCode = HttpStatus.ok;
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
        await request.response.close();
      case '/fail':
        final bytes = utf8.encode('server error');
        request.response.statusCode = HttpStatus.internalServerError;
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
        await request.response.close();
      case '/slow_fail':
        final gateKey = request.uri.queryParameters['gate'] ?? 'default_fail';
        final gate = gates[gateKey];
        if (gate != null) {
          await gate.future;
        }
        final bytes = utf8.encode('slow server error');
        request.response.statusCode = HttpStatus.internalServerError;
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
        await request.response.close();
      default:
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
    }
  }

  Completer<void> createGate(String key) {
    final completer = Completer<void>();
    gates[key] = completer;
    return completer;
  }

  void releaseAllGates() {
    for (final completer in gates.values) {
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
    gates.clear();
  }

  setUpAll(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    tempDir = await Directory.systemTemp.createTemp('dependent_task_test_');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => tempDir.path,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (MethodCall call) async => ['wifi'],
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://${server.address.address}:${server.port}';
    server.listen(handleRequest);

    FileDownloader(persistentStorage: _InMemoryStorage());
    await FileDownloader().configure(
      desktopConfig: (Config.tempFilePath, tempDir.path),
    );
    await registerCallbackLogicalTaskHandler();
  });

  tearDownAll(() async {
    releaseAllGates();
    await server.close(force: true);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
    debugDefaultTargetPlatformOverride = null;
  });

  setUp(() async {
    _executedCallbacks.clear();
    releaseAllGates();
    await FileDownloader().reset();
    DesktopDownloader().resetDependentStateForTesting();
    FileDownloader().unregisterCallbacks();
  });

  tearDown(() async {
    releaseAllGates();
    await FileDownloader().reset();
    DesktopDownloader().resetDependentStateForTesting();
    FileDownloader().unregisterCallbacks();
  });

  test('multi-task fan-in waits until all prerequisites complete (DownloadTask & CallbackTask)', () async {
    final gateA = createGate('faninA');
    final gateB = createGate('faninB');

    final taskA = DownloadTask(
      taskId: 'fanin_a',
      url: '$baseUrl/slow?gate=faninA',
      filename: 'fanin_a.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final taskB = DownloadTask(
      taskId: 'fanin_b',
      url: '$baseUrl/slow?gate=faninB',
      filename: 'fanin_b.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final depDownload = DownloadTask(
      taskId: 'fanin_dep_dl',
      url: '$baseUrl/ok',
      filename: 'fanin_dep.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(
        startAfterTaskIds: [taskA.taskId, taskB.taskId],
        startAfterRequires: TaskStatus.complete,
      ),
    );
    final depCallback = CallbackTask.create(
      taskId: 'fanin_dep_cb',
      callback: _dependentCallback,
      data: {'label': 'fanin_cb'},
      options: TaskOptions(
        startAfterTaskIds: [taskA.taskId, taskB.taskId],
        startAfterRequires: TaskStatus.complete,
      ),
    );

    final statuses = <String, List<TaskStatus>>{};
    final completers = <String, Completer<TaskStatus>>{
      taskA.taskId: Completer<TaskStatus>(),
      taskB.taskId: Completer<TaskStatus>(),
      depDownload.taskId: Completer<TaskStatus>(),
      depCallback.taskId: Completer<TaskStatus>(),
    };

    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        statuses
            .putIfAbsent(update.task.taskId, () => <TaskStatus>[])
            .add(update.status);
        if (update.status.isFinalState) {
          final c = completers[update.task.taskId];
          if (c != null && !c.isCompleted) {
            c.complete(update.status);
          }
        }
      },
    );

    expect(await FileDownloader().enqueue(taskA), isTrue);
    expect(await FileDownloader().enqueue(taskB), isTrue);
    expect(await FileDownloader().enqueue(depDownload), isTrue);
    expect(await FileDownloader().enqueue(depCallback), isTrue);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(statuses[depDownload.taskId], equals([TaskStatus.enqueued]));
    expect(statuses[depCallback.taskId], equals([TaskStatus.enqueued]));
    expect(_executedCallbacks, isEmpty);

    // Release A only: dependent tasks must still be waiting on B.
    gateA.complete();
    expect(await completers[taskA.taskId]!.future, equals(TaskStatus.complete));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(completers[depDownload.taskId]!.isCompleted, isFalse);
    expect(completers[depCallback.taskId]!.isCompleted, isFalse);
    expect(_executedCallbacks, isEmpty);

    // Release B: both dependents should now run and complete.
    gateB.complete();
    expect(await completers[taskB.taskId]!.future, equals(TaskStatus.complete));
    expect(
      await completers[depDownload.taskId]!.future,
      equals(TaskStatus.complete),
    );
    expect(
      await completers[depCallback.taskId]!.future,
      equals(TaskStatus.complete),
    );

    expect(_executedCallbacks, equals(['fanin_cb']));
    expect(statuses[depDownload.taskId], contains(TaskStatus.running));
    expect(statuses[depCallback.taskId], contains(TaskStatus.running));
  });

  test('startAfterRequires mismatch emits canceled and cascades down dependent chain', () async {
    final gateA = createGate('cascadeA');
    final gateB = createGate('cascadeB');

    final taskA = DownloadTask(
      taskId: 'cascade_a',
      url: '$baseUrl/slow?gate=cascadeA',
      filename: 'cascade_a.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final taskB = DownloadTask(
      taskId: 'cascade_b',
      url: '$baseUrl/slow_fail?gate=cascadeB',
      filename: 'cascade_b.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final taskC = DownloadTask(
      taskId: 'cascade_c',
      url: '$baseUrl/ok',
      filename: 'cascade_c.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(
        startAfterTaskIds: [taskA.taskId, taskB.taskId],
        startAfterRequires: TaskStatus.complete,
      ),
    );
    final taskD = DownloadTask(
      taskId: 'cascade_d',
      url: '$baseUrl/ok',
      filename: 'cascade_d.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(
        startAfterTaskIds: [taskC.taskId],
        startAfterRequires: TaskStatus.complete,
      ),
    );

    final finalStatuses = <String, Completer<TaskStatus>>{
      taskA.taskId: Completer<TaskStatus>(),
      taskB.taskId: Completer<TaskStatus>(),
      taskC.taskId: Completer<TaskStatus>(),
      taskD.taskId: Completer<TaskStatus>(),
    };

    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.status.isFinalState) {
          final c = finalStatuses[update.task.taskId];
          if (c != null && !c.isCompleted) {
            c.complete(update.status);
          }
        }
      },
    );

    expect(await FileDownloader().enqueue(taskA), isTrue);
    expect(await FileDownloader().enqueue(taskB), isTrue);
    expect(await FileDownloader().enqueue(taskC), isTrue);
    expect(await FileDownloader().enqueue(taskD), isTrue);

    gateB.complete();

    expect(
      await finalStatuses[taskB.taskId]!.future,
      equals(TaskStatus.failed),
    );
    expect(
      await finalStatuses[taskC.taskId]!.future,
      equals(TaskStatus.canceled),
    );
    expect(
      await finalStatuses[taskD.taskId]!.future,
      equals(TaskStatus.canceled),
    );

    gateA.complete();
    expect(
      await finalStatuses[taskA.taskId]!.future,
      equals(TaskStatus.complete),
    );
  });

  test('startAfterRequires: TaskStatus.failed runs fallback CallbackTask on failure', () async {
    final failTask = DownloadTask(
      taskId: 'fail_prereq',
      url: '$baseUrl/fail',
      filename: 'fail_prereq.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final fallbackCb = CallbackTask.create(
      taskId: 'fail_fallback_cb',
      callback: _dependentCallback,
      data: {'label': 'fallback_ran'},
      options: TaskOptions(
        startAfterTaskIds: [failTask.taskId],
        startAfterRequires: TaskStatus.failed,
      ),
    );

    final done = Completer<TaskStatus>();
    final prereqDone = Completer<TaskStatus>();
    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.task.taskId == failTask.taskId &&
            update.status.isFinalState) {
          if (!prereqDone.isCompleted) prereqDone.complete(update.status);
        }
        if (update.task.taskId == fallbackCb.taskId &&
            update.status.isFinalState) {
          if (!done.isCompleted) done.complete(update.status);
        }
      },
    );

    expect(await FileDownloader().enqueue(failTask), isTrue);
    expect(await FileDownloader().enqueue(fallbackCb), isTrue);
    expect(await prereqDone.future, equals(TaskStatus.failed));
    expect(await done.future, equals(TaskStatus.complete));
    expect(_executedCallbacks, equals(['fallback_ran']));
  });

  test(
    'startAfterRequires: null runs cleanup CallbackTask on any final state',
    () async {
      final failTask = DownloadTask(
        taskId: 'any_prereq',
        url: '$baseUrl/fail',
        filename: 'any_prereq.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final cleanupCb = CallbackTask.create(
        taskId: 'any_cleanup_cb',
        callback: _dependentCallback,
        data: {'label': 'cleanup_ran'},
        options: TaskOptions(
          startAfterTaskIds: [failTask.taskId],
          startAfterRequires: null,
        ),
      );

      final done = Completer<TaskStatus>();
      FileDownloader().registerCallbacks(
        taskStatusCallback: (update) {
          if (update.task.taskId == cleanupCb.taskId &&
              update.status.isFinalState) {
            if (!done.isCompleted) done.complete(update.status);
          }
        },
      );

      expect(await FileDownloader().enqueue(failTask), isTrue);
      expect(await FileDownloader().enqueue(cleanupCb), isTrue);
      expect(await done.future, equals(TaskStatus.complete));
      expect(_executedCallbacks, equals(['cleanup_ran']));
    },
  );

  test('10-second recent-completions window handles match, mismatch, and unknown ids', () async {
    final okTask = DownloadTask(
      taskId: 'recent_ok',
      url: '$baseUrl/ok',
      filename: 'recent_ok.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final failTask = DownloadTask(
      taskId: 'recent_fail',
      url: '$baseUrl/fail',
      filename: 'recent_fail.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );

    final okDone = Completer<TaskStatus>();
    final failDone = Completer<TaskStatus>();
    final depDone = Completer<TaskStatus>();
    final rejectedStatuses = <TaskStatus>[];

    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        switch (update.task.taskId) {
          case 'recent_ok' when update.status.isFinalState:
            if (!okDone.isCompleted) okDone.complete(update.status);
          case 'recent_fail' when update.status.isFinalState:
            if (!failDone.isCompleted) failDone.complete(update.status);
          case 'recent_dep_ok' when update.status.isFinalState:
            if (!depDone.isCompleted) depDone.complete(update.status);
          case 'recent_dep_mismatch' || 'recent_dep_unknown':
            rejectedStatuses.add(update.status);
          default:
            break;
        }
      },
    );

    expect(await FileDownloader().enqueue(okTask), isTrue);
    expect(await FileDownloader().enqueue(failTask), isTrue);
    expect(await okDone.future, equals(TaskStatus.complete));
    expect(await failDone.future, equals(TaskStatus.failed));

    // Recently completed matching prerequisite -> starts immediately.
    final depOk = DownloadTask(
      taskId: 'recent_dep_ok',
      url: '$baseUrl/ok',
      filename: 'recent_dep_ok.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(
        startAfterTaskIds: [okTask.taskId],
        startAfterRequires: TaskStatus.complete,
      ),
    );
    expect(await FileDownloader().enqueue(depOk), isTrue);
    expect(await depDone.future, equals(TaskStatus.complete));

    // Recently failed prerequisite when complete is required -> rejected with false.
    final depMismatch = DownloadTask(
      taskId: 'recent_dep_mismatch',
      url: '$baseUrl/ok',
      filename: 'recent_dep_mismatch.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(
        startAfterTaskIds: [failTask.taskId],
        startAfterRequires: TaskStatus.complete,
      ),
    );
    expect(await FileDownloader().enqueue(depMismatch), isFalse);

    // Unknown prerequisite -> rejected with false.
    final depUnknown = DownloadTask(
      taskId: 'recent_dep_unknown',
      url: '$baseUrl/ok',
      filename: 'recent_dep_unknown.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(
        startAfterTaskIds: ['nonexistent_task_id'],
        startAfterRequires: TaskStatus.complete,
      ),
    );
    expect(await FileDownloader().enqueue(depUnknown), isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(rejectedStatuses, isEmpty);
  });

  test('cycle rejection prevents self-cycles and indirect cycles', () async {
    final selfCycle = DownloadTask(
      taskId: 'self_cycle',
      url: '$baseUrl/ok',
      filename: 'self_cycle.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      options: TaskOptions(startAfterTaskIds: ['self_cycle']),
    );
    expect(await FileDownloader().enqueue(selfCycle), isFalse);

    final gateA = createGate('cycleA');
    final taskA = DownloadTask(
      taskId: 'cycle_a',
      url: '$baseUrl/slow?gate=cycleA',
      filename: 'cycle_a.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
    );
    final taskB = DownloadTask(
      taskId: 'cycle_b',
      url: '$baseUrl/ok',
      filename: 'cycle_b.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      options: TaskOptions(startAfterTaskIds: ['cycle_a']),
    );
    // Indirect cycle: waiting task cannot also be superseded into a cycle if
    // task_c depends on cycle_b while cycle_b already depends on cycle_c -> wait:
    // test indirect cycle by rejecting task that forms cycle via duplicate/mutual
    // graph edges if a waiting task references a descendant:
    expect(await FileDownloader().enqueue(taskA), isTrue);
    expect(await FileDownloader().enqueue(taskB), isTrue);

    // Enqueueing a second task with the same id as an existing waiting/active
    // prerequisite that depends on its descendant would create a cycle.
    final duplicateCycle = DownloadTask(
      taskId: 'cycle_a',
      url: '$baseUrl/ok',
      filename: 'cycle_a_dup.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      options: TaskOptions(startAfterTaskIds: ['cycle_b']),
    );
    expect(await FileDownloader().enqueue(duplicateCycle), isFalse);

    gateA.complete();
  });

  test('cancelTaskWithId cancels waiting dependent task and reset clears dependents', () async {
    final gateA = createGate('cancelA');
    final taskA = DownloadTask(
      taskId: 'cancel_prereq_a',
      url: '$baseUrl/slow?gate=cancelA',
      filename: 'cancel_a.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final depCancel = DownloadTask(
      taskId: 'dep_to_cancel',
      url: '$baseUrl/ok',
      filename: 'dep_to_cancel.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(startAfterTaskIds: [taskA.taskId]),
    );
    final depReset = DownloadTask(
      taskId: 'dep_to_reset',
      url: '$baseUrl/ok',
      filename: 'dep_to_reset.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(startAfterTaskIds: [taskA.taskId]),
    );

    final canceledCompleter = Completer<TaskStatus>();
    final resetStatuses = <TaskStatus>[];
    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.task.taskId == depCancel.taskId &&
            update.status == TaskStatus.canceled) {
          if (!canceledCompleter.isCompleted) {
            canceledCompleter.complete(update.status);
          }
        }
        if (update.task.taskId == depReset.taskId) {
          resetStatuses.add(update.status);
        }
      },
    );

    expect(await FileDownloader().enqueue(taskA), isTrue);
    expect(await FileDownloader().enqueue(depCancel), isTrue);
    expect(await FileDownloader().enqueue(depReset), isTrue);

    var tasks = await FileDownloader().allTasks();
    expect(
      tasks.map((t) => t.taskId),
      containsAll([depCancel.taskId, depReset.taskId]),
    );

    expect(await FileDownloader().cancelTaskWithId(depCancel.taskId), isTrue);
    expect(await canceledCompleter.future, equals(TaskStatus.canceled));

    tasks = await FileDownloader().allTasks();
    expect(tasks.map((t) => t.taskId), isNot(contains(depCancel.taskId)));
    expect(tasks.map((t) => t.taskId), contains(depReset.taskId));

    await FileDownloader().reset();
    gateA.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));

    tasks = await FileDownloader().allTasks();
    expect(tasks.where((t) => t.taskId == depReset.taskId), isEmpty);
    expect(
      resetStatuses,
      containsAll([TaskStatus.enqueued, TaskStatus.canceled]),
    );

    // Enqueue and complete a prerequisite, verify recent completions work,
    // then call reset() again and confirm recent completions are cleared.
    final prereq2 = DownloadTask(
      taskId: 'reset_prereq_2',
      url: '$baseUrl/ok',
      filename: 'reset_prereq_2.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final prereq2Done = Completer<void>();
    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.task.taskId == prereq2.taskId &&
            update.status.isFinalState &&
            !prereq2Done.isCompleted) {
          prereq2Done.complete();
        }
      },
    );
    expect(await FileDownloader().enqueue(prereq2), isTrue);
    await prereq2Done.future;

    await FileDownloader().reset();
    final postResetDep = DownloadTask(
      taskId: 'post_reset_dep',
      url: '$baseUrl/ok',
      filename: 'post_reset_dep.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      options: TaskOptions(startAfterTaskIds: [prereq2.taskId]),
    );
    expect(await FileDownloader().enqueue(postResetDep), isFalse);
  });

  test('pause and resume on waiting dependent DownloadTask', () async {
    final gateA = createGate('pauseA');
    final taskA = DownloadTask(
      taskId: 'pause_prereq_a',
      url: '$baseUrl/slow?gate=pauseA',
      filename: 'pause_a.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final depTask = DownloadTask(
      taskId: 'pause_dep',
      url: '$baseUrl/ok',
      filename: 'pause_dep.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      allowPause: true,
      updates: Updates.status,
      options: TaskOptions(
        startAfterTaskIds: [taskA.taskId],
        startAfterRequires: TaskStatus.complete,
      ),
    );

    final pausedCompleter = Completer<void>();
    final depComplete = Completer<TaskStatus>();
    final prereqComplete = Completer<TaskStatus>();

    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.task.taskId == taskA.taskId && update.status.isFinalState) {
          if (!prereqComplete.isCompleted) {
            prereqComplete.complete(update.status);
          }
        }
        if (update.task.taskId == depTask.taskId) {
          if (update.status == TaskStatus.paused &&
              !pausedCompleter.isCompleted) {
            pausedCompleter.complete();
          } else if (update.status == TaskStatus.complete &&
              !depComplete.isCompleted) {
            depComplete.complete(update.status);
          }
        }
      },
    );

    expect(await FileDownloader().enqueue(taskA), isTrue);
    expect(await FileDownloader().enqueue(depTask), isTrue);

    expect(await FileDownloader().pause(depTask), isTrue);
    await pausedCompleter.future;

    // Completing prerequisite while depTask is paused must NOT run depTask yet.
    gateA.complete();
    expect(await prereqComplete.future, equals(TaskStatus.complete));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(depComplete.isCompleted, isFalse);

    // Resuming depTask sees taskA in recent completions and runs immediately.
    expect(await FileDownloader().resume(depTask), isTrue);
    expect(await depComplete.future, equals(TaskStatus.complete));
  });

  test('24-hour expiration purge runs only once every 100 store accesses', () async {
    final gateA = createGate('purgeA');
    final taskA = DownloadTask(
      taskId: 'purge_prereq_a',
      url: '$baseUrl/slow?gate=purgeA',
      filename: 'purge_a.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final oldDep = DownloadTask(
      taskId: 'old_dep_task',
      url: '$baseUrl/ok',
      filename: 'old_dep.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
      options: TaskOptions(startAfterTaskIds: [taskA.taskId]),
    );

    final canceledCompleter = Completer<TaskStatus>();
    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.task.taskId == oldDep.taskId &&
            update.status == TaskStatus.canceled) {
          if (!canceledCompleter.isCompleted) {
            canceledCompleter.complete(update.status);
          }
        }
      },
    );

    expect(await FileDownloader().enqueue(taskA), isTrue);
    expect(await FileDownloader().enqueue(oldDep), isTrue);

    final futureNow = DateTime.now().toUtc().add(const Duration(hours: 25));

    // Advance access counter up to 98, then call allTasks() (access 99):
    // stale dependent task must still remain queued.
    while (DesktopDownloader().dependentStoreAccessCountForTesting < 98) {
      DesktopDownloader().purgeExpiredDependentTasksForTesting(now: futureNow);
    }
    final remainingBefore100 = await FileDownloader().allTasks();
    expect(DesktopDownloader().dependentStoreAccessCountForTesting, equals(99));
    expect(canceledCompleter.isCompleted, isFalse);
    expect(remainingBefore100.map((t) => t.taskId), contains(oldDep.taskId));

    // 100th store access triggers the 24h expiration purge (which also
    // emits canceled -> _onTaskFinalStatus, incrementing access count to 101).
    DesktopDownloader().purgeExpiredDependentTasksForTesting(now: futureNow);
    expect(
      DesktopDownloader().dependentStoreAccessCountForTesting,
      greaterThanOrEqualTo(100),
    );
    expect(await canceledCompleter.future, equals(TaskStatus.canceled));
    final remainingAfter100 = await FileDownloader().allTasks();
    expect(
      remainingAfter100.map((t) => t.taskId),
      isNot(contains(oldDep.taskId)),
    );

    gateA.complete();
  });

  test('composes startAfterTaskIds with earliestStartTime', () async {
    final prereq = DownloadTask(
      taskId: 'compose_prereq',
      url: '$baseUrl/ok',
      filename: 'compose_prereq.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      updates: Updates.status,
    );
    final scheduledAt = DateTime.now().toUtc().add(
      const Duration(milliseconds: 500),
    );
    final composedDep = CallbackTask.create(
      taskId: 'compose_dep_cb',
      callback: _dependentCallback,
      data: {'label': 'composed'},
      options: TaskOptions(
        startAfterTaskIds: [prereq.taskId],
        startAfterRequires: TaskStatus.complete,
        earliestStartTime: scheduledAt,
      ),
    );

    final prereqDone = Completer<TaskStatus>();
    final depDone = Completer<TaskStatus>();
    DateTime? depRanAt;

    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.task.taskId == prereq.taskId && update.status.isFinalState) {
          if (!prereqDone.isCompleted) prereqDone.complete(update.status);
        }
        if (update.task.taskId == composedDep.taskId) {
          if (update.status == TaskStatus.running) {
            depRanAt = DateTime.now().toUtc();
          } else if (update.status.isFinalState && !depDone.isCompleted) {
            depDone.complete(update.status);
          }
        }
      },
    );

    expect(await FileDownloader().enqueue(prereq), isTrue);
    expect(await FileDownloader().enqueue(composedDep), isTrue);

    // Prerequisite completes promptly, before earliestStartTime arrives.
    expect(await prereqDone.future, equals(TaskStatus.complete));
    expect(depDone.isCompleted, isFalse);

    expect(await depDone.future, equals(TaskStatus.complete));
    expect(_executedCallbacks, equals(['composed']));
    expect(depRanAt, isNotNull);
    expect(
      depRanAt!.isAfter(scheduledAt.subtract(const Duration(milliseconds: 50))),
      isTrue,
    );
  });

  group('ANY-match semantics (failed / notFound / canceled) wait for all prerequisites', () {
    test('B fails while A still active: waits for A to finish, then launches cleanup', () async {
      final gateA = createGate('anyFailFirstA');
      final gateB = createGate('anyFailFirstB');

      final taskA = DownloadTask(
        taskId: 'any1_a',
        url: '$baseUrl/slow?gate=anyFailFirstA',
        filename: 'any1_a.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final taskB = DownloadTask(
        taskId: 'any1_b',
        url: '$baseUrl/slow_fail?gate=anyFailFirstB',
        filename: 'any1_b.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final cleanup = CallbackTask.create(
        taskId: 'any1_cleanup',
        callback: _dependentCallback,
        data: {'label': 'any1_cleanup'},
        options: TaskOptions(
          startAfterTaskIds: [taskA.taskId, taskB.taskId],
          startAfterRequires: TaskStatus.failed,
        ),
      );

      final finalStatuses = <String, Completer<TaskStatus>>{
        taskA.taskId: Completer<TaskStatus>(),
        taskB.taskId: Completer<TaskStatus>(),
        cleanup.taskId: Completer<TaskStatus>(),
      };
      FileDownloader().registerCallbacks(
        taskStatusCallback: (update) {
          if (update.status.isFinalState) {
            final c = finalStatuses[update.task.taskId];
            if (c != null && !c.isCompleted) {
              c.complete(update.status);
            }
          }
        },
      );

      expect(await FileDownloader().enqueue(taskA), isTrue);
      expect(await FileDownloader().enqueue(taskB), isTrue);
      expect(await FileDownloader().enqueue(cleanup), isTrue);

      // B fails while A is still active: cleanup must wait for A.
      gateB.complete();
      expect(
        await finalStatuses[taskB.taskId]!.future,
        equals(TaskStatus.failed),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(finalStatuses[cleanup.taskId]!.isCompleted, isFalse);
      expect(_executedCallbacks, isEmpty);

      // A finishes: now cleanup runs and completes.
      gateA.complete();
      expect(
        await finalStatuses[taskA.taskId]!.future,
        equals(TaskStatus.complete),
      );
      expect(
        await finalStatuses[cleanup.taskId]!.future,
        equals(TaskStatus.complete),
      );
      expect(_executedCallbacks, equals(['any1_cleanup']));
    });

    test('A completes first, B fails second: not canceled early and launches after B fails', () async {
      final gateA = createGate('anyCompFirstA');
      final gateB = createGate('anyCompFirstB');

      final taskA = DownloadTask(
        taskId: 'any2_a',
        url: '$baseUrl/slow?gate=anyCompFirstA',
        filename: 'any2_a.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final taskB = DownloadTask(
        taskId: 'any2_b',
        url: '$baseUrl/slow_fail?gate=anyCompFirstB',
        filename: 'any2_b.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final cleanup = CallbackTask.create(
        taskId: 'any2_cleanup',
        callback: _dependentCallback,
        data: {'label': 'any2_cleanup'},
        options: TaskOptions(
          startAfterTaskIds: [taskA.taskId, taskB.taskId],
          startAfterRequires: TaskStatus.failed,
        ),
      );

      final finalStatuses = <String, Completer<TaskStatus>>{
        taskA.taskId: Completer<TaskStatus>(),
        taskB.taskId: Completer<TaskStatus>(),
        cleanup.taskId: Completer<TaskStatus>(),
      };
      FileDownloader().registerCallbacks(
        taskStatusCallback: (update) {
          if (update.status.isFinalState) {
            final c = finalStatuses[update.task.taskId];
            if (c != null && !c.isCompleted) {
              c.complete(update.status);
            }
          }
        },
      );

      expect(await FileDownloader().enqueue(taskA), isTrue);
      expect(await FileDownloader().enqueue(taskB), isTrue);
      expect(await FileDownloader().enqueue(cleanup), isTrue);

      gateA.complete();
      expect(
        await finalStatuses[taskA.taskId]!.future,
        equals(TaskStatus.complete),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(finalStatuses[cleanup.taskId]!.isCompleted, isFalse);

      gateB.complete();
      expect(
        await finalStatuses[taskB.taskId]!.future,
        equals(TaskStatus.failed),
      );
      expect(
        await finalStatuses[cleanup.taskId]!.future,
        equals(TaskStatus.complete),
      );
      expect(_executedCallbacks, equals(['any2_cleanup']));
    });

    test('both A and B complete with startAfterRequires: TaskStatus.failed -> waits for both then emits canceled', () async {
      final gateA = createGate('anyAllOkA');
      final gateB = createGate('anyAllOkB');

      final taskA = DownloadTask(
        taskId: 'any3_a',
        url: '$baseUrl/slow?gate=anyAllOkA',
        filename: 'any3_a.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final taskB = DownloadTask(
        taskId: 'any3_b',
        url: '$baseUrl/slow?gate=anyAllOkB',
        filename: 'any3_b.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final cleanup = CallbackTask.create(
        taskId: 'any3_cleanup',
        callback: _dependentCallback,
        data: {'label': 'any3_cleanup'},
        options: TaskOptions(
          startAfterTaskIds: [taskA.taskId, taskB.taskId],
          startAfterRequires: TaskStatus.failed,
        ),
      );

      final finalStatuses = <String, Completer<TaskStatus>>{
        taskA.taskId: Completer<TaskStatus>(),
        taskB.taskId: Completer<TaskStatus>(),
        cleanup.taskId: Completer<TaskStatus>(),
      };
      FileDownloader().registerCallbacks(
        taskStatusCallback: (update) {
          if (update.status.isFinalState) {
            final c = finalStatuses[update.task.taskId];
            if (c != null && !c.isCompleted) {
              c.complete(update.status);
            }
          }
        },
      );

      expect(await FileDownloader().enqueue(taskA), isTrue);
      expect(await FileDownloader().enqueue(taskB), isTrue);
      expect(await FileDownloader().enqueue(cleanup), isTrue);

      gateA.complete();
      expect(
        await finalStatuses[taskA.taskId]!.future,
        equals(TaskStatus.complete),
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(finalStatuses[cleanup.taskId]!.isCompleted, isFalse);

      gateB.complete();
      expect(
        await finalStatuses[taskB.taskId]!.future,
        equals(TaskStatus.complete),
      );
      expect(
        await finalStatuses[cleanup.taskId]!.future,
        equals(TaskStatus.canceled),
      );
      expect(_executedCallbacks, isEmpty);
    });

    test('10s recent-completions combinations in ANY mode handle wait, launch, and discard', () async {
      final gateB1 = createGate('recentAnyB1');
      final gateB2 = createGate('recentAnyB2');

      final okDoneTask = DownloadTask(
        taskId: 'rec_any_ok1',
        url: '$baseUrl/ok',
        filename: 'rec_any_ok1.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final okDoneTask2 = DownloadTask(
        taskId: 'rec_any_ok2',
        url: '$baseUrl/ok',
        filename: 'rec_any_ok2.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final failDoneTask = DownloadTask(
        taskId: 'rec_any_fail1',
        url: '$baseUrl/fail',
        filename: 'rec_any_fail1.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final activeFailB = DownloadTask(
        taskId: 'rec_any_active_fail_b',
        url: '$baseUrl/slow_fail?gate=recentAnyB1',
        filename: 'rec_any_active_fail_b.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );
      final activeOkB = DownloadTask(
        taskId: 'rec_any_active_ok_b',
        url: '$baseUrl/slow?gate=recentAnyB2',
        filename: 'rec_any_active_ok_b.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        updates: Updates.status,
      );

      final completers = <String, Completer<TaskStatus>>{
        okDoneTask.taskId: Completer<TaskStatus>(),
        okDoneTask2.taskId: Completer<TaskStatus>(),
        failDoneTask.taskId: Completer<TaskStatus>(),
        activeFailB.taskId: Completer<TaskStatus>(),
        activeOkB.taskId: Completer<TaskStatus>(),
        'dep_case1': Completer<TaskStatus>(),
        'dep_case2': Completer<TaskStatus>(),
        'dep_case3': Completer<TaskStatus>(),
      };
      final rejectedUpdates = <TaskStatus>[];

      FileDownloader().registerCallbacks(
        taskStatusCallback: (update) {
          if (update.task.taskId == 'dep_case4_discard') {
            rejectedUpdates.add(update.status);
            return;
          }
          if (update.status.isFinalState) {
            final c = completers[update.task.taskId];
            if (c != null && !c.isCompleted) {
              c.complete(update.status);
            }
          }
        },
      );

      expect(await FileDownloader().enqueue(okDoneTask), isTrue);
      expect(await FileDownloader().enqueue(okDoneTask2), isTrue);
      expect(await FileDownloader().enqueue(failDoneTask), isTrue);
      await Future.wait([
        completers[okDoneTask.taskId]!.future,
        completers[okDoneTask2.taskId]!.future,
        completers[failDoneTask.taskId]!.future,
      ]);

      // Case 1: A completed (10s cache) + B active -> waits for B, launches when B fails.
      expect(await FileDownloader().enqueue(activeFailB), isTrue);
      final dep1 = CallbackTask.create(
        taskId: 'dep_case1',
        callback: _dependentCallback,
        data: {'label': 'case1'},
        options: TaskOptions(
          startAfterTaskIds: [okDoneTask.taskId, activeFailB.taskId],
          startAfterRequires: TaskStatus.failed,
        ),
      );
      expect(await FileDownloader().enqueue(dep1), isTrue);
      expect(completers['dep_case1']!.isCompleted, isFalse);

      // Case 2: A failed (10s cache) + B active -> waits until B completes, then launches.
      expect(await FileDownloader().enqueue(activeOkB), isTrue);
      final dep2 = CallbackTask.create(
        taskId: 'dep_case2',
        callback: _dependentCallback,
        data: {'label': 'case2'},
        options: TaskOptions(
          startAfterTaskIds: [failDoneTask.taskId, activeOkB.taskId],
          startAfterRequires: TaskStatus.failed,
        ),
      );
      expect(await FileDownloader().enqueue(dep2), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(completers['dep_case2']!.isCompleted, isFalse);

      gateB1.complete();
      gateB2.complete();
      expect(
        await completers['dep_case1']!.future,
        equals(TaskStatus.complete),
      );
      expect(
        await completers['dep_case2']!.future,
        equals(TaskStatus.complete),
      );

      // Case 3: A failed (10s cache) + B completed (10s cache) -> starts immediately.
      final dep3 = CallbackTask.create(
        taskId: 'dep_case3',
        callback: _dependentCallback,
        data: {'label': 'case3'},
        options: TaskOptions(
          startAfterTaskIds: [failDoneTask.taskId, okDoneTask.taskId],
          startAfterRequires: TaskStatus.failed,
        ),
      );
      expect(await FileDownloader().enqueue(dep3), isTrue);
      expect(
        await completers['dep_case3']!.future,
        equals(TaskStatus.complete),
      );

      // Case 4: A completed (10s cache) + B completed (10s cache) -> discarded (false).
      final dep4 = CallbackTask.create(
        taskId: 'dep_case4_discard',
        callback: _dependentCallback,
        data: {'label': 'case4'},
        options: TaskOptions(
          startAfterTaskIds: [okDoneTask.taskId, okDoneTask2.taskId],
          startAfterRequires: TaskStatus.failed,
        ),
      );
      expect(await FileDownloader().enqueue(dep4), isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(rejectedUpdates, isEmpty);
      expect(_executedCallbacks, unorderedEquals(['case1', 'case2', 'case3']));
    });
  });
}
