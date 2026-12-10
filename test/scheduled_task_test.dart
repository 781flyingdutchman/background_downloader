import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/callback_task.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _InMemoryStorage implements PersistentStorage {
  final Map<String, TaskRecord> _records = {};
  final Map<String, Task> _paused = {};
  final Map<String, ResumeData> _resume = {};

  @override
  (String, int) get currentDatabaseVersion => ('InMemory', 1);

  @override
  Future<(String, int)> get storedDatabaseVersion async => ('InMemory', 1);

  @override
  Future<void> initialize() async {}

  @override
  Future<void> storeTaskRecord(TaskRecord record) async {
    _records[record.taskId] = record;
  }

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) async =>
      _records[taskId];

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() async =>
      _records.values.toList();

  @override
  Future<void> removeTaskRecord(String? taskId) async {
    if (taskId == null) {
      _records.clear();
    } else {
      _records.remove(taskId);
    }
  }

  @override
  Future<void> storePausedTask(Task task) async {
    _paused[task.taskId] = task;
  }

  @override
  Future<Task?> retrievePausedTask(String taskId) async => _paused[taskId];

  @override
  Future<List<Task>> retrieveAllPausedTasks() async => _paused.values.toList();

  @override
  Future<void> removePausedTask(String? taskId) async {
    if (taskId == null) {
      _paused.clear();
    } else {
      _paused.remove(taskId);
    }
  }

  @override
  Future<void> storeResumeData(ResumeData resumeData) async {
    _resume[resumeData.taskId] = resumeData;
  }

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async =>
      _resume[taskId];

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async =>
      _resume.values.toList();

  @override
  Future<void> removeResumeData(String? taskId) async {
    if (taskId == null) {
      _resume.clear();
    } else {
      _resume.remove(taskId);
    }
  }
}

final List<String> _executedCallbackIds = [];

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _scheduledTestCallback(
  LogicalTaskContext context,
) async {
  _executedCallbackIds.add(context.task.taskId);
  await Future<void>.delayed(const Duration(milliseconds: 20));
  return TaskStatusUpdate(
    context.task,
    TaskStatus.complete,
    null,
    'done:${CallbackTask.dataOf(context)['tag']}',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late HttpServer server;
  late int port;
  late int downloadRequests;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('scheduled_desktop_test_');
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
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    FileDownloader(persistentStorage: _InMemoryStorage());
    await FileDownloader().configure(
      desktopConfig: (Config.tempFilePath, tempDir.path),
    );
    await registerCallbackLogicalTaskHandler();
    debugDefaultTargetPlatformOverride = null;

    downloadRequests = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    port = server.port;
    server.listen((request) async {
      downloadRequests++;
      request.response.statusCode = 200;
      request.response.headers.set('Accept-Ranges', 'bytes');
      request.response.write('scheduled-payload');
      await request.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    downloadRequests = 0;
    _executedCallbackIds.clear();
  });

  tearDown(() async {
    await FileDownloader().reset();
    await FileDownloader().reset(group: 'scheduledGroup');
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'schedules DownloadTask until earliestStartTime and executes once',
    () async {
      final statuses = <TaskStatus>[];
      final completer = Completer<TaskStatusUpdate>();
      FileDownloader().registerCallbacks(
        group: 'scheduledGroup',
        taskStatusCallback: (update) {
          statuses.add(update.status);
          if (update.status.isFinalState && !completer.isCompleted) {
            completer.complete(update);
          }
        },
      );

      final startAt = DateTime.now().add(const Duration(milliseconds: 250));
      final task = DownloadTask(
        taskId: 'sched-dl-1',
        url: 'http://127.0.0.1:$port/file.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'sched1.txt',
        group: 'scheduledGroup',
        options: TaskOptions(earliestStartTime: startAt),
      );

      expect(await FileDownloader().enqueue(task), isTrue);
      expect(statuses, [TaskStatus.enqueued]);
      expect(downloadRequests, 0);
      expect(await FileDownloader().taskForId('sched-dl-1'), isNotNull);
      expect(
        (await FileDownloader().allTasks(group: 'scheduledGroup'))
            .map((t) => t.taskId),
        contains('sched-dl-1'),
      );

      // Should still not have hit the server before earliestStartTime
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(downloadRequests, 0);

      final finalUpdate = await completer.future.timeout(
        const Duration(seconds: 5),
      );
      expect(
        finalUpdate.status,
        TaskStatus.complete,
        reason: finalUpdate.exception?.toString(),
      );
      expect(statuses, [
        TaskStatus.enqueued,
        TaskStatus.running,
        TaskStatus.complete,
      ]);
      expect(downloadRequests, 1);
      expect(await FileDownloader().taskForId('sched-dl-1'), isNull);
    },
  );

  test(
    'schedules CallbackTask and emits enqueued -> running -> complete',
    () async {
      final statuses = <TaskStatus>[];
      final completer = Completer<TaskStatusUpdate>();
      FileDownloader().registerCallbacks(
        group: 'scheduledGroup',
        taskStatusCallback: (update) {
          statuses.add(update.status);
          if (update.status.isFinalState && !completer.isCompleted) {
            completer.complete(update);
          }
        },
      );

      final task = CallbackTask.create(
        callback: _scheduledTestCallback,
        earliestStartTime: DateTime.now().add(
          const Duration(milliseconds: 200),
        ),
        data: const {'tag': 'hourly'},
        taskId: 'sched-cb-1',
        group: 'scheduledGroup',
      );

      expect(await FileDownloader().enqueue(task), isTrue);
      expect(statuses, [TaskStatus.enqueued]);
      expect(_executedCallbackIds, isEmpty);
      expect(await FileDownloader().taskForId('sched-cb-1'), isNotNull);

      final finalUpdate = await completer.future.timeout(
        const Duration(seconds: 5),
      );
      expect(
        finalUpdate.status,
        TaskStatus.complete,
        reason: finalUpdate.exception?.toString(),
      );
      expect(finalUpdate.responseBody, 'done:hourly');
      expect(_executedCallbackIds, ['sched-cb-1']);
      expect(statuses, [
        TaskStatus.enqueued,
        TaskStatus.running,
        TaskStatus.complete,
      ]);
    },
  );

  test('cancel and reset prevent scheduled tasks from running', () async {
    final statuses = <String, List<TaskStatus>>{};
    FileDownloader().registerCallbacks(
      group: 'scheduledGroup',
      taskStatusCallback: (update) {
        statuses.putIfAbsent(update.task.taskId, () => []).add(update.status);
      },
    );

    final dlTask = DownloadTask(
      taskId: 'sched-cancel-dl',
      url: 'http://127.0.0.1:$port/cancel.txt',
      directory: tempDir.path,
      baseDirectory: BaseDirectory.root,
      filename: 'cancel.txt',
      group: 'scheduledGroup',
      options: TaskOptions(
        earliestStartTime: DateTime.now().add(
          const Duration(milliseconds: 200),
        ),
      ),
    );
    final cbTask = CallbackTask.create(
      callback: _scheduledTestCallback,
      earliestStartTime: DateTime.now().add(const Duration(milliseconds: 200)),
      taskId: 'sched-reset-cb',
      group: 'scheduledGroup',
    );

    await FileDownloader().enqueue(dlTask);
    await FileDownloader().enqueue(cbTask);

    expect(await FileDownloader().cancelTaskWithId('sched-cancel-dl'), isTrue);
    expect(await FileDownloader().reset(group: 'scheduledGroup'), 1);

    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(downloadRequests, 0);
    expect(_executedCallbackIds, isEmpty);
    expect(statuses['sched-cancel-dl'], [
      TaskStatus.enqueued,
      TaskStatus.canceled,
    ]);
    expect(statuses['sched-reset-cb'], [
      TaskStatus.enqueued,
      TaskStatus.canceled,
    ]);
  });

  test(
    'pause and resume on scheduled DownloadTask resumes immediately',
    () async {
      final statuses = <TaskStatus>[];
      final completer = Completer<TaskStatusUpdate>();
      FileDownloader().registerCallbacks(
        group: 'scheduledGroup',
        taskStatusCallback: (update) {
          statuses.add(update.status);
          if (update.status.isFinalState && !completer.isCompleted) {
            completer.complete(update);
          }
        },
      );

      final task = DownloadTask(
        taskId: 'sched-pause-dl',
        url: 'http://127.0.0.1:$port/pause.txt',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'pause.txt',
        group: 'scheduledGroup',
        allowPause: true,
        options: TaskOptions(
          earliestStartTime: DateTime.now().add(const Duration(seconds: 30)),
        ),
      );

      await FileDownloader().enqueue(task);
      expect(await FileDownloader().pause(task), isTrue);
      expect(statuses, [TaskStatus.enqueued, TaskStatus.paused]);

      // Resume should execute immediately without waiting 30s
      expect(await FileDownloader().resume(task), isTrue);
      final finalUpdate = await completer.future.timeout(
        const Duration(seconds: 5),
      );
      expect(
        finalUpdate.status,
        TaskStatus.complete,
        reason: finalUpdate.exception?.toString(),
      );
      expect(downloadRequests, 1);
    },
  );

  test('past earliestStartTime executes immediately', () async {
    final result = await FileDownloader()
        .execute(
          CallbackTask.create(
            callback: _scheduledTestCallback,
            earliestStartTime: DateTime.now().subtract(
              const Duration(seconds: 5),
            ),
            data: const {'tag': 'past'},
            taskId: 'sched-past-cb',
          ),
        )
        .timeout(const Duration(seconds: 5));
    expect(result.status, TaskStatus.complete);
    expect(result.responseBody, 'done:past');
  });
}
