import 'dart:convert';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _InMemoryPersistentStorage implements PersistentStorage {
  final Map<String, TaskRecord> records = {};
  final Map<String, Task> pausedTasks = {};
  final Map<String, ResumeData> resumeData = {};

  @override
  Future<void> initialize() async {}

  @override
  Future<void> storeTaskRecord(TaskRecord record) async {
    records[record.taskId] = record;
  }

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) async =>
      records[taskId];

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() async =>
      records.values.toList();

  @override
  Future<void> removeTaskRecord(String? taskId) async {
    if (taskId == null) {
      records.clear();
    } else {
      records.remove(taskId);
    }
  }

  @override
  (String, int) get currentDatabaseVersion => ('', 0);

  @override
  Future<(String, int)> get storedDatabaseVersion async => ('', 0);

  @override
  Future<void> removePausedTask(String? taskId) async {
    if (taskId == null) {
      pausedTasks.clear();
    } else {
      pausedTasks.remove(taskId);
    }
  }

  @override
  Future<void> removeResumeData(String? taskId) async {
    if (taskId == null) {
      resumeData.clear();
    } else {
      resumeData.remove(taskId);
    }
  }

  @override
  Future<List<Task>> retrieveAllPausedTasks() async =>
      pausedTasks.values.toList();

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async =>
      resumeData.values.toList();

  @override
  Future<Task?> retrievePausedTask(String taskId) async => pausedTasks[taskId];

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async =>
      resumeData[taskId];

  @override
  Future<void> storePausedTask(Task task) async {
    pausedTasks[task.taskId] = task;
  }

  @override
  Future<void> storeResumeData(ResumeData resumeData) async {
    this.resumeData[resumeData.taskId] = resumeData;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var enqueueResult = true;
  MethodCall? lastEnqueueCall;
  MethodCall? lastAllTasksCall;
  final updateNotificationCalls = <MethodCall>[];

  setUpAll(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => '/tmp',
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.fluttercommunity.plus/connectivity'),
      (MethodCall call) async => ['wifi'],
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('com.bbflight.background_downloader'),
      (MethodCall call) async => switch (call.method) {
        'enqueue' => () {
          lastEnqueueCall = call;
          return enqueueResult;
        }(),
        'updateNotification' => () {
          updateNotificationCalls.add(call);
          return null;
        }(),
        'pause' || 'resume' || 'cancelTasksWithIds' => true,
        'enqueueAll' => (jsonDecode(
          call.arguments[0] as String,
        ) as List).map((_) => enqueueResult).toList(),
        'reset' => 0,
        'platformVersion' => '34',
        'allTasks' => () {
          lastAllTasksCall = call;
          return <dynamic>[];
        }(),
        'taskForId' => null,
        'popResumeData' || 'popStatusUpdates' || 'popProgressUpdates' => '{}',
        _ => null,
      },
    );
    FileDownloader(persistentStorage: _InMemoryPersistentStorage());
  });

  setUp(() {
    enqueueResult = true;
    lastEnqueueCall = null;
    lastAllTasksCall = null;
    updateNotificationCalls.clear();
    FileDownloader().destroy();
  });

  tearDown(() {
    FileDownloader().destroy();
    FileDownloader().isConnected = true;
  });

  group('Failure handling', () {
    test('failure fails a task without retries immediately', () async {
      final downloader = FileDownloader().downloaderForTesting;
      final statuses = <TaskStatus>[];
      final subscription = FileDownloader().updates.listen((update) {
        if (update is TaskStatusUpdate) statuses.add(update.status);
      });
      final task = DownloadTask(url: 'https://example.com/file.bin');
      downloader.processStatusUpdate(
        TaskStatusUpdate(
          task,
          TaskStatus.failed,
          TaskConnectionException('Connection lost'),
        ),
      );
      await Future.delayed(const Duration(milliseconds: 50));
      expect(statuses, equals([TaskStatus.failed]));
      expect(downloader.tasksWaitingToRetry, isEmpty);
      await subscription.cancel();
    });

    test('failure on task with retries schedules retry via backoff', () async {
      final downloader = FileDownloader().downloaderForTesting;
      downloader.handlesRetriesNativelyForTesting = false;
      addTearDown(() => downloader.handlesRetriesNativelyForTesting = null);
      final statuses = <TaskStatus>[];
      final subscription = FileDownloader().updates.listen((update) {
        if (update is TaskStatusUpdate) statuses.add(update.status);
      });
      final task = DownloadTask(
        url: 'https://example.com/file.bin',
        retries: 2,
      );
      downloader.processStatusUpdate(
        TaskStatusUpdate(
          task,
          TaskStatus.failed,
          TaskConnectionException('Connection lost'),
        ),
      );
      await Future.delayed(const Duration(milliseconds: 50));
      expect(statuses, equals([TaskStatus.waitingToRetry]));
      expect(downloader.tasksWaitingToRetry, contains(task));
      expect(task.retriesRemaining, equals(1));
      await subscription.cancel();
    });

    test(
      'canceling task waiting to retry sends canceled notification update',
      () async {
        FileDownloader().configureNotificationForGroup(
          'retry-group',
          running: const TaskNotification(
            'Running',
            '{numFinished}/{numTotal}',
          ),
          groupNotificationId: 'retry-group-notif',
        );
        final downloader = FileDownloader().downloaderForTesting;
        downloader.handlesRetriesNativelyForTesting = false;
        addTearDown(() => downloader.handlesRetriesNativelyForTesting = null);
        final statuses = <TaskStatus>[];
        final subscription = FileDownloader().updates.listen((update) {
          if (update is TaskStatusUpdate) statuses.add(update.status);
        });
        final task = DownloadTask(
          url: 'https://example.com/file.bin',
          group: 'retry-group',
          retries: 2,
        );
        downloader.processStatusUpdate(
          TaskStatusUpdate(
            task,
            TaskStatus.failed,
            TaskConnectionException('Connection lost'),
          ),
        );
        await Future.delayed(const Duration(milliseconds: 50));
        expect(downloader.tasksWaitingToRetry, contains(task));
        expect(await FileDownloader().cancelTaskWithId(task.taskId), isTrue);
        await Future.delayed(const Duration(milliseconds: 50));
        expect(downloader.tasksWaitingToRetry, isEmpty);
        expect(
          statuses,
          equals([TaskStatus.waitingToRetry, TaskStatus.canceled]),
        );
        expect(updateNotificationCalls, hasLength(1));
        final args = updateNotificationCalls.single.arguments as List;
        final sentConfig =
            jsonDecode(args[1] as String) as Map<String, dynamic>;
        expect(sentConfig['groupNotificationId'], equals('retry-group-notif'));
        expect(args[2], equals(TaskStatus.canceled.index));
        await subscription.cancel();
      },
    );

    test(
      'native mode passes waitingToRetry through and forwards allTasks filter',
      () async {
        final downloader = FileDownloader().downloaderForTesting;
        expect(downloader.handlesRetriesNatively, isTrue);
        final statuses = <TaskStatus>[];
        final subscription = FileDownloader().updates.listen((update) {
          if (update is TaskStatusUpdate) statuses.add(update.status);
        });
        final task = DownloadTask(
          url: 'https://example.com/file.bin',
          group: 'native-retry-group',
          retries: 2,
        );
        downloader.processStatusUpdate(
          TaskStatusUpdate(
            task.copyWith(retriesRemaining: 1),
            TaskStatus.waitingToRetry,
          ),
        );
        await Future.delayed(const Duration(milliseconds: 50));
        expect(statuses, equals([TaskStatus.waitingToRetry]));
        expect(downloader.tasksWaitingToRetry, isEmpty);

        await FileDownloader().allTasks(
          group: 'native-retry-group',
          includeTasksWaitingToRetry: false,
        );
        expect(
          lastAllTasksCall?.arguments,
          equals(['native-retry-group', false]),
        );
        await subscription.cancel();
      },
    );
  });

  group('enqueueAndAwait when enqueue fails', () {
    test('callbacks and elapsed time timer are removed', () async {
      enqueueResult = false;
      final statuses = <TaskStatus>[];
      var elapsedTimeCalls = 0;
      final task = DownloadTask(url: 'https://example.com/file.bin');
      final result = await FileDownloader().download(
        task,
        onStatus: statuses.add,
        onElapsedTime: (_) => elapsedTimeCalls++,
        elapsedTimeInterval: const Duration(milliseconds: 10),
      );
      expect(result.status, equals(TaskStatus.failed));
      await Future.delayed(const Duration(milliseconds: 100));
      expect(elapsedTimeCalls, equals(0));
      // a later update for the same task must not reach the stale callback
      FileDownloader().downloaderForTesting.processStatusUpdate(
        TaskStatusUpdate(task, TaskStatus.complete),
      );
      await Future.delayed(const Duration(milliseconds: 50));
      expect(statuses, equals([TaskStatus.failed]));
      expect(FileDownloader().downloaderForTesting.awaitTasks, isEmpty);
    });
  });

  group('Task.notificationConfig', () {
    test('is used on enqueue, overrides group config, survives json', () async {
      FileDownloader().configureNotificationForGroup(
        FileDownloader.defaultGroup,
        complete: const TaskNotification('Group complete', ''),
      );
      final task = DownloadTask(
        url: 'https://example.com/file.bin',
        notificationConfig: TaskNotificationConfig(
          complete: const TaskNotification('Task complete', ''),
        ),
      );
      expect(await FileDownloader().enqueue(task), isTrue);
      final sentConfig = jsonDecode(
        (lastEnqueueCall!.arguments as List)[1] as String,
      );
      expect(sentConfig['complete']['title'], equals('Task complete'));
      // a task restored from json (e.g. for a retry) has no notificationConfig,
      // but the registered configuration still applies
      final restoredTask = Task.createFromJson(
        FileDownloader().withNamespacedGroup(task).toJson(),
      );
      expect(restoredTask.notificationConfig, isNull);
      expect(
        FileDownloader().downloaderForTesting
            .notificationConfigForTask(restoredTask)
            ?.complete
            ?.title,
        equals('Task complete'),
      );
    });

    test('is used on enqueueAll', () async {
      final task = DownloadTask(
        url: 'https://example.com/file.bin',
        notificationConfig: TaskNotificationConfig(
          running: const TaskNotification('Task running', ''),
        ),
      );
      expect(await FileDownloader().enqueueAll([task]), equals([true]));
      expect(
        FileDownloader().notificationConfigForTask(task)?.running?.title,
        equals('Task running'),
      );
    });

    test('groupNotificationId configuration with tokens', () async {
      FileDownloader().configureNotificationForGroup(
        'packs',
        running: const TaskNotification(
          'My app',
          'Downloading: {numFinished} of {numTotal}, {progress}',
        ),
        error: const TaskNotification('My app', 'Download failed'),
        progressBar: true,
        groupNotificationId: 'packs-run',
      );
      final task = DownloadTask(
        url: 'https://example.com/file.bin',
        group: 'packs',
      );
      final config = FileDownloader().notificationConfigForTask(task);
      expect(config?.groupNotificationId, equals('packs-run'));
      expect(config?.running?.title, equals('My app'));
      expect(
        config?.running?.body,
        equals('Downloading: {numFinished} of {numTotal}, {progress}'),
      );
      expect(config?.complete, isNull);
      expect(config?.error?.body, equals('Download failed'));
      expect(config?.progressBar, isTrue);
    });
  });

  group('H12: expectedFileSize, reset, Batch failure, canResumeTask', () {
    test(
      'preserves expectedFileSize across progress and final status DB updates',
      () async {
        await FileDownloader().trackTasks(markDownloadedComplete: false);
        final downloader = FileDownloader().downloaderForTesting;
        final task = DownloadTask(
          taskId: 'h12_size_task',
          url: 'https://example.com/sized.bin',
          updates: Updates.statusAndProgress,
        );
        downloader.processStatusUpdate(
          TaskStatusUpdate(task, TaskStatus.running),
        );
        downloader.processProgressUpdate(TaskProgressUpdate(task, 0.5, 4096));
        downloader.processStatusUpdate(
          TaskStatusUpdate(task, TaskStatus.complete),
        );
        await downloader.flushDatabaseUpdates();
        final record = await FileDownloader().database.recordForId(task.taskId);
        expect(record?.expectedFileSize, equals(4096));
      },
    );

    test('reset completes awaitTasks completers with canceled and clears callbacks', () async {
      final task = DownloadTask(
        taskId: 'h12_reset_task',
        url: 'https://example.com/reset.bin',
        group: 'h12_reset_group',
        allowPause: true,
      );
      final statuses = <TaskStatus>[];
      final future = FileDownloader().download(task, onStatus: statuses.add);
      await Future.delayed(const Duration(milliseconds: 30));
      await FileDownloader().reset(group: 'h12_reset_group');
      final result = await future.timeout(const Duration(seconds: 2));
      expect(result.status, equals(TaskStatus.canceled));
      expect(statuses, equals([TaskStatus.canceled]));
      expect(FileDownloader().downloaderForTesting.awaitTasks, isEmpty);
      expect(
        FileDownloader().downloaderForTesting.canResumeTask.containsKey(task),
        isFalse,
      );
    });

    test('downloadBatch counts enqueue failures in batch results and clears canResumeTask', () async {
      enqueueResult = false;
      final task = DownloadTask(
        taskId: 'h12_batch_fail',
        url: 'https://example.com/batch_fail.bin',
        allowPause: true,
      );
      final progressCalls = <(int, int)>[];
      final batch = await FileDownloader().downloadBatch(
        [task],
        batchProgressCallback: (succeeded, failed) {
          progressCalls.add((succeeded, failed));
        },
      );
      expect(batch.numFailed, equals(1));
      expect(batch.numSucceeded, equals(0));
      expect(progressCalls, contains((0, 1)));
      expect(
        FileDownloader().downloaderForTesting.canResumeTask.containsKey(task),
        isFalse,
      );
    });
  });
}
