import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:background_downloader/background_downloader.dart';

class InMemoryPersistentStorage implements PersistentStorage {
  final Map<String, TaskRecord> records = {};
  final Map<String, ResumeData> resumeData = {};
  final Map<String, Task> pausedTasks = {};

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
  late InMemoryPersistentStorage testStorage;
  final List<String> methodCalls = [];

  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall call) async => '/tmp',
        );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/connectivity'),
          (MethodCall call) async => ['wifi'],
        );

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.bbflight.background_downloader'),
          (MethodCall call) async {
            methodCalls.add(call.method);
            switch (call.method) {
              case 'enqueue':
                if ((call.arguments as List).first.toString().contains(
                  'h9_bad_enqueue',
                )) {
                  return false;
                }
                return true;
              case 'pause':
              case 'cancelTasksWithIds':
                return true;
              case 'resume':
                final args = call.arguments as List;
                final taskJson =
                    jsonDecode(args[0] as String) as Map<String, dynamic>;
                final taskId = taskJson['taskId'] as String?;
                return taskId != null &&
                    testStorage.resumeData.containsKey(taskId);
              case 'taskCanResume':
                final taskJson = jsonDecode(
                  call.arguments as String,
                ) as Map<String, dynamic>;
                final taskId = taskJson['taskId'] as String?;
                return taskId != null &&
                    testStorage.resumeData.containsKey(taskId);
              case 'pausedTasks':
                final group = call.arguments as String?;
                return testStorage.pausedTasks.values
                    .where((t) => group == null || t.group == group)
                    .map((t) => jsonEncode(t.toJson()))
                    .toList();
              case 'getResumeData':
                final rd = testStorage.resumeData[call.arguments as String];
                return rd == null ? null : jsonEncode(rd.toJson());
              case 'setResumeData':
                final rd = ResumeData.fromJsonString(call.arguments as String);
                testStorage.resumeData[rd.taskId] = rd;
                return true;
              case 'removeResumeData':
                final taskId = call.arguments as String?;
                if (taskId == null) {
                  testStorage.resumeData.clear();
                } else {
                  testStorage.resumeData.remove(taskId);
                }
                return null;
              case 'enqueueAll':
                final tasksJson =
                    jsonDecode(call.arguments[0] as String) as List;
                return tasksJson.map((_) => true).toList();
              case 'reset':
                return 0;
              case 'platformVersion':
                return '34';
              case 'allTasks':
                return <dynamic>[];
              case 'taskForId':
                return null;
              default:
                return null;
            }
          },
        );
    testStorage = InMemoryPersistentStorage();
    FileDownloader(persistentStorage: testStorage);
  });

  setUp(() {
    testStorage.records.clear();
    testStorage.resumeData.clear();
    testStorage.pausedTasks.clear();
    methodCalls.clear();
  });

  tearDown(() {
    FileDownloader().destroy();
  });

  group('Namespacing & Group Isolation on FileDownloader', () {
    test('FileDownloader.scoped returns cached multiton per namespace', () {
      final defaultDownloader = FileDownloader();
      expect(defaultDownloader.hasNamespace, isFalse);
      expect(defaultDownloader.namespace, isNull);

      final downloaderA1 = FileDownloader.scoped('pkg_a');
      final downloaderA2 = FileDownloader.scoped('pkg_a');
      final downloaderB = FileDownloader.scoped('pkg_b');

      expect(downloaderA1.hasNamespace, isTrue);
      expect(downloaderA1.namespace, equals('pkg_a'));
      expect(identical(downloaderA1, downloaderA2), isTrue);
      expect(identical(downloaderA1, downloaderB), isFalse);
      expect(identical(downloaderA1, defaultDownloader), isFalse);
    });

    test('namespacedGroup correctly scopes default and custom groups', () {
      final defaultDownloader = FileDownloader();
      expect(defaultDownloader.namespacedGroup(null), equals('default'));
      expect(defaultDownloader.namespacedGroup('default'), equals('default'));
      expect(defaultDownloader.namespacedGroup('models'), equals('models'));
      expect(defaultDownloader.originalGroup('default'), equals('default'));
      expect(defaultDownloader.originalGroup('models'), equals('models'));

      final downloaderA = FileDownloader.scoped('pkg_a');
      final downloaderB = FileDownloader.scoped('pkg_b');

      expect(downloaderA.namespacedGroup(null), equals('pkg_a.default'));
      expect(downloaderA.namespacedGroup('default'), equals('pkg_a.default'));
      expect(downloaderA.namespacedGroup('models'), equals('pkg_a.models'));

      expect(downloaderB.namespacedGroup(null), equals('pkg_b.default'));
      expect(downloaderB.namespacedGroup('models'), equals('pkg_b.models'));

      expect(downloaderA.originalGroup('pkg_a.default'), equals('default'));
      expect(downloaderA.originalGroup('pkg_a.models'), equals('models'));
    });

    test(
      'withNamespacedGroup modifies task group without altering other fields',
      () {
        final defaultDownloader = FileDownloader();
        final standardTask = DownloadTask(
          url: 'https://example.com/file.bin',
          filename: 'file.bin',
          group: 'my_group',
        );
        expect(
          defaultDownloader.withNamespacedGroup(standardTask).group,
          equals('my_group'),
        );
        expect(
          defaultDownloader.withoutNamespacedGroup(standardTask).group,
          equals('my_group'),
        );

        final scopedDownloader = FileDownloader.scoped('ai_engine');
        final task = DownloadTask(
          url: 'https://example.com/weights.bin',
          filename: 'weights.bin',
          group: 'weights',
          metaData: 'meta_data_123',
          displayName: 'Gemma 2B Weights',
        );

        final namespacedTask = scopedDownloader.withNamespacedGroup(task);
        expect(namespacedTask.group, equals('ai_engine.weights'));
        expect(namespacedTask.url, equals(task.url));
        expect(namespacedTask.filename, equals(task.filename));
        expect(namespacedTask.metaData, equals(task.metaData));
        expect(namespacedTask.displayName, equals(task.displayName));
      },
    );

    test('Two scoped downloaders remain strictly isolated', () {
      final downloaderA = FileDownloader.scoped('namespace_a');
      final downloaderB = FileDownloader.scoped('namespace_b');

      final taskA = DownloadTask(
        taskId: 'task_a',
        url: 'https://example.com/file_a.bin',
        filename: 'file_a.bin',
        group: 'common_group',
      );
      final taskB = DownloadTask(
        taskId: 'task_b',
        url: 'https://example.com/file_b.bin',
        filename: 'file_b.bin',
        group: 'common_group',
      );

      final nTaskA = downloaderA.withNamespacedGroup(taskA);
      final nTaskB = downloaderB.withNamespacedGroup(taskB);

      expect(nTaskA.group, equals('namespace_a.common_group'));
      expect(nTaskB.group, equals('namespace_b.common_group'));
      expect(nTaskA.group, isNot(equals(nTaskB.group)));
    });

    test('C3: scoped rescheduleKilledTasks does not hijack root or other namespace tasks', () async {
      final scopedA = FileDownloader.scoped('ns_a');
      final scopedB = FileDownloader.scoped('ns_b');
      await FileDownloader().trackTasks();

      final rootTask = DownloadTask(
        taskId: 'c3_root_task',
        url: 'https://example.com/root.bin',
      );
      final taskA = DownloadTask(
        taskId: 'c3_a_task',
        url: 'https://example.com/a.bin',
        group: 'custom',
      );
      final taskB = DownloadTask(
        taskId: 'c3_b_task',
        url: 'https://example.com/b.bin',
      );

      await testStorage.storeTaskRecord(
        TaskRecord(rootTask, TaskStatus.running, 0.2, -1),
      );
      await testStorage.storeTaskRecord(
        TaskRecord(
          scopedA.withNamespacedGroup(taskA),
          TaskStatus.running,
          0.3,
          -1,
        ),
      );
      await testStorage.storeTaskRecord(
        TaskRecord(
          scopedB.withNamespacedGroup(taskB),
          TaskStatus.waitingToRetry,
          -4.0,
          -1,
        ),
      );

      final (succeeded, failed) = await scopedA.rescheduleKilledTasks();
      expect(failed, isEmpty);
      expect(succeeded.map((t) => t.taskId), equals(['c3_a_task']));
      expect(succeeded.first.group, equals('custom'));

      // Root and ns_b records must still exist untouched in storage
      expect(
        (await testStorage.retrieveTaskRecord('c3_root_task'))?.task.group,
        equals('default'),
      );
      expect(
        (await testStorage.retrieveTaskRecord('c3_b_task'))?.task.group,
        equals('ns_b.default'),
      );
    });
  });

  group('Transfer Object & Lifecycle', () {
    late FileDownloader downloader;
    late DownloadTask task;

    setUp(() {
      downloader = FileDownloader.scoped('e2e_sim');
      task = DownloadTask(
        taskId: 'sim_task_1',
        url: 'https://example.com/dataset.tar.gz',
        filename: 'dataset.tar.gz',
        displayName: 'Training Dataset',
      );
    });

    test(
      'Full lifecycle: enqueued -> running -> progress -> complete',
      () async {
        final transfer = await downloader.transfers.start(task);
        expect(transfer.status, equals(TaskStatus.enqueued));
        expect(transfer.progress, isNull);

        final progressValues = <double>[];
        transfer.progressNotifier.addListener(() {
          if (transfer.progress != null) progressValues.add(transfer.progress!);
        });

        // Simulate native platform progress
        transfer.updateStatus(
          TaskStatusUpdate(transfer.task, TaskStatus.running),
        );
        expect(transfer.status, equals(TaskStatus.running));

        transfer.updateProgress(
          TaskProgressUpdate(
            transfer.task,
            0.25,
            10000000,
            1.2,
            const Duration(seconds: 8),
          ),
        );
        expect(transfer.progress, equals(0.25));
        expect(transfer.networkSpeed, equals(1.2));
        expect(
          transfer.timeRemainingNotifier.value,
          equals(const Duration(seconds: 8)),
        );

        transfer.updateProgress(
          TaskProgressUpdate(
            transfer.task,
            0.50,
            10000000,
            1.5,
            const Duration(seconds: 5),
          ),
        );
        expect(transfer.progress, equals(0.50));

        transfer.updateProgress(
          TaskProgressUpdate(
            transfer.task,
            0.75,
            10000000,
            1.8,
            const Duration(seconds: 2),
          ),
        );
        expect(transfer.progress, equals(0.75));

        transfer.updateProgress(
          TaskProgressUpdate(transfer.task, 1.0, 10000000, 2.0, Duration.zero),
        );
        transfer.updateStatus(
          TaskStatusUpdate(transfer.task, TaskStatus.complete),
        );

        expect(transfer.status, equals(TaskStatus.complete));
        expect(transfer.progress, equals(1.0));

        final result = await transfer.result;
        expect(result.status, equals(TaskStatus.complete));
        expect(progressValues, containsAllInOrder([0.25, 0.50, 0.75, 1.0]));
      },
    );

    test('C2: does not duplicate status updates or clobber response metadata via database updates', () async {
      final trackedTask = DownloadTask(
        taskId: 'c2_metadata_task',
        url: 'https://example.com/c2.json',
        filename: 'c2.json',
        updates: Updates.statusAndProgress,
      );
      final t = await downloader.transfers.start(trackedTask);
      final receivedStatuses = <TaskStatus>[];
      final sub = t.statusUpdates.listen((u) => receivedStatuses.add(u.status));

      final base = FileDownloader().downloaderForTesting;
      final nsTask = downloader.withNamespacedGroup(trackedTask);
      base.processStatusUpdate(TaskStatusUpdate(nsTask, TaskStatus.running));
      base.processProgressUpdate(
        TaskProgressUpdate(nsTask, 0.5, 1000, 1.0, const Duration(seconds: 1)),
      );
      base.processStatusUpdate(
        TaskStatusUpdate(
          nsTask,
          TaskStatus.complete,
          null,
          '{"ok":true}',
          {'content-type': 'application/json'},
          200,
          'application/json',
          'utf-8',
        ),
      );
      await Future.delayed(const Duration(milliseconds: 100));
      await pumpEventQueue();

      expect(
        receivedStatuses,
        equals([TaskStatus.running, TaskStatus.complete]),
      );
      expect(t.status, equals(TaskStatus.complete));
      expect(t.progress, equals(1.0));
      final res = await t.result;
      expect(res.responseBody, equals('{"ok":true}'));
      expect(res.responseStatusCode, equals(200));
      expect(res.mimeType, equals('application/json'));
      expect(res.charSet, equals('utf-8'));
      await sub.cancel();
    });

    test(
      'Simulated fatal error completes transfer with failure status',
      () async {
        final transfer = await downloader.transfers.start(task);
        transfer.updateStatus(
          TaskStatusUpdate(transfer.task, TaskStatus.running),
        );

        final exception = TaskHttpException('404 Not Found', 404);
        transfer.updateStatus(
          TaskStatusUpdate(transfer.task, TaskStatus.notFound, exception),
        );

        expect(transfer.status, equals(TaskStatus.notFound));
        expect(transfer.exception, equals(exception));

        final result = await transfer.result;
        expect(result.status, equals(TaskStatus.notFound));
        expect(result.exception, equals(exception));
      },
    );

    test('Simulated pause and resume lifecycle', () async {
      final transfer = await downloader.transfers.start(task);
      transfer.updateStatus(
        TaskStatusUpdate(transfer.task, TaskStatus.running),
      );
      transfer.updateProgress(TaskProgressUpdate(transfer.task, 0.40));

      // Pause
      transfer.updateStatus(TaskStatusUpdate(transfer.task, TaskStatus.paused));
      expect(transfer.status, equals(TaskStatus.paused));
      expect(transfer.progress, equals(0.40));

      // Resume
      transfer.updateStatus(
        TaskStatusUpdate(transfer.task, TaskStatus.running),
      );
      transfer.updateProgress(TaskProgressUpdate(transfer.task, 0.80));
      expect(transfer.status, equals(TaskStatus.running));
      expect(transfer.progress, equals(0.80));

      transfer.updateStatus(
        TaskStatusUpdate(transfer.task, TaskStatus.complete),
      );
      expect(transfer.status, equals(TaskStatus.complete));
      expect(transfer.progress, equals(1.0));
    });

    test(
      'Native enqueuing when requiring Wi-Fi on cellular connection',
      () async {
        downloader.isWiFi = false;
        downloader.isConnected = true;

        final wifiTask = DownloadTask(
          taskId: 'wifi_task_1',
          url: 'https://example.com/big_file.zip',
          filename: 'big_file.zip',
          requiresWiFi: true,
        );

        final transfer = await downloader.transfers.start(wifiTask);
        expect(transfer.status, equals(TaskStatus.enqueued));
        expect(transfer.holdReason, equals(TransferHoldReason.waitingForWiFi));
        expect(transfer.isWaitingForWiFi, isTrue);

        // Transition to running clears hold reason
        transfer.updateStatus(
          TaskStatusUpdate(transfer.task, TaskStatus.running),
        );
        expect(transfer.holdReason, equals(TransferHoldReason.none));
        expect(transfer.isWaitingForWiFi, isFalse);

        // Reset
        downloader.isWiFi = true;
      },
    );

    test('Native enqueuing when offline and dynamic hold reason on connection loss', () async {
      downloader.isConnected = false;

      final offlineTask = DownloadTask(
        taskId: 'offline_task_1',
        url: 'https://example.com/offline.zip',
        filename: 'offline.zip',
      );

      final transfer = await downloader.transfers.start(offlineTask);
      expect(transfer.status, equals(TaskStatus.enqueued));
      expect(transfer.holdReason, equals(TransferHoldReason.offline));
      expect(transfer.isOffline, isTrue);

      // Transition to running clears hold reason
      transfer.updateStatus(
        TaskStatusUpdate(transfer.task, TaskStatus.running),
      );
      expect(transfer.holdReason, equals(TransferHoldReason.none));

      // Network loss while running transitions to waitingToRetry and sets offline hold reason
      transfer.updateStatus(
        TaskStatusUpdate(transfer.task, TaskStatus.waitingToRetry),
      );
      expect(transfer.holdReason, equals(TransferHoldReason.offline));
      expect(transfer.isOffline, isTrue);

      // Reset
      downloader.isConnected = true;
    });
  });

  group('getOrStart & Transfer Lookups', () {
    late FileDownloader downloader;

    setUp(() {
      downloader = FileDownloader.scoped('model_cache');
    });

    test('Matches existing completed transfer by physical destination across random taskIds', () async {
      final originalTask = DownloadTask(
        taskId: 'original_session_task_id',
        url: 'https://example.com/gemma-2b.bin',
        filename: 'gemma-2b.bin',
      );

      final transfer = await downloader.transfers.start(originalTask);
      transfer.updateStatus(
        TaskStatusUpdate(transfer.task, TaskStatus.complete),
      );
      expect(transfer.status, equals(TaskStatus.complete));

      final newTaskWithRandomId = DownloadTask(
        taskId: 'new_random_id_54321',
        url: 'https://example.com/gemma-2b.bin',
        filename: 'gemma-2b.bin',
      );

      final matchedTransfer = await downloader.transfers.getOrStart(
        newTaskWithRandomId,
      );
      expect(matchedTransfer.taskId, equals(originalTask.taskId));
      expect(matchedTransfer.status, equals(TaskStatus.complete));
      expect(matchedTransfer.progress, equals(1.0));
    });

    test('Matches by custom matchBy predicate', () async {
      final task = DownloadTask(
        taskId: 'model_abc',
        url: 'https://example.com/model.bin',
        filename: 'model.bin',
        metaData: 'model_v2_quantized',
      );

      final transfer = await downloader.transfers.start(task);
      transfer.updateStatus(
        TaskStatusUpdate(transfer.task, TaskStatus.running),
      );

      final matched = downloader.transfers.forTask(
        DownloadTask(url: 'https://other.com/temp.bin', filename: 'temp.bin'),
        matchBy: (existing) => existing.metaData == 'model_v2_quantized',
      );

      expect(matched, isNotNull);
      expect(matched!.taskId, equals('model_abc'));
    });

    test('Lookups by URL, ID, and indexing operator', () async {
      final task = DownloadTask(
        taskId: 'lookup_id_1',
        url: 'https://example.com/video.mp4',
        filename: 'video.mp4',
      );

      final transfer = await downloader.transfers.start(task);

      expect(
        downloader.transfers.forUrl('https://example.com/video.mp4'),
        equals(transfer),
      );
      expect(downloader.transfers.forId('lookup_id_1'), equals(transfer));
      expect(downloader.transfers['lookup_id_1'], equals(transfer));
      expect(downloader.transfers.forUrl('https://nonexistent.com'), isNull);
    });

    test('Simulated app restart: getOrStart and rehydrateFromDatabase restore transfer from database', () async {
      await downloader.trackTasks();

      final persistedTask = DownloadTask(
        taskId: 'persisted_task_42',
        url: 'https://example.com/database_model.bin',
        filename: 'database_model.bin',
        group: 'models',
      );

      final namespacedTask = downloader.withNamespacedGroup(persistedTask);
      final record = TaskRecord(
        namespacedTask,
        TaskStatus.complete,
        1.0,
        1048576,
      );
      await downloader.database.updateRecord(record);

      // Simulate app termination by clearing in-memory state
      await downloader.transfers.clear();
      expect(downloader.transfers.all(), isEmpty);
      expect(downloader.transfers.forId('persisted_task_42'), isNull);

      // getOrStart should find record in database and rehydrate it
      final rehydratedTransfer = await downloader.transfers.getOrStart(
        persistedTask,
      );
      expect(rehydratedTransfer.taskId, equals('persisted_task_42'));
      expect(rehydratedTransfer.status, equals(TaskStatus.complete));
      expect(rehydratedTransfer.progress, equals(1.0));
      expect(
        downloader.transfers.forId('persisted_task_42'),
        equals(rehydratedTransfer),
      );

      // Clear again and test rehydrateFromDatabase
      await downloader.transfers.clear();
      expect(downloader.transfers.all(), isEmpty);

      final rehydratedList = await downloader.transfers.rehydrateFromDatabase();
      expect(rehydratedList.length, equals(1));
      expect(rehydratedList.first.taskId, equals('persisted_task_42'));
      expect(downloader.transfers.all().length, equals(1));
      expect(downloader.transfers.completed().length, equals(1));
    });
  });

  group('startAll & getOrStartAll (Batch)', () {
    late FileDownloader downloader;

    setUp(() {
      downloader = FileDownloader.scoped('batch_test');
    });

    test(
      'startAll tracks aggregate progress across multiple transfers',
      () async {
        final tasks = List.generate(
          3,
          (i) => DownloadTask(
            taskId: 'batch_task_$i',
            url: 'https://example.com/part_$i.bin',
            filename: 'part_$i.bin',
          ),
        );

        final progressEvents = <(int, int)>[];
        final transfers = await downloader.transfers.startAll(
          tasks,
          onProgress: (succeeded, failed) {
            progressEvents.add((succeeded, failed));
          },
        );

        expect(transfers.length, equals(3));

        // Complete transfer 0
        transfers[0].updateStatus(
          TaskStatusUpdate(transfers[0].task, TaskStatus.complete),
        );
        await Future.delayed(const Duration(milliseconds: 10));
        expect(progressEvents.last, equals((1, 0)));

        // Complete transfer 1
        transfers[1].updateStatus(
          TaskStatusUpdate(transfers[1].task, TaskStatus.complete),
        );
        await Future.delayed(const Duration(milliseconds: 10));
        expect(progressEvents.last, equals((2, 0)));

        // Fail transfer 2
        transfers[2].updateStatus(
          TaskStatusUpdate(transfers[2].task, TaskStatus.failed),
        );
        await Future.delayed(const Duration(milliseconds: 10));
        expect(progressEvents.last, equals((2, 1)));
      },
    );

    test('getOrStartAll reuses existing and starts remaining', () async {
      final task1 = DownloadTask(
        taskId: 'part_1',
        url: 'https://example.com/p1.bin',
        filename: 'p1.bin',
      );
      final task2 = DownloadTask(
        taskId: 'part_2',
        url: 'https://example.com/p2.bin',
        filename: 'p2.bin',
      );

      // Start and complete task1 first
      final t1 = await downloader.transfers.start(task1);
      t1.updateStatus(TaskStatusUpdate(task1, TaskStatus.complete));

      // Now call getOrStartAll with task1 (completed) and task2 (new)
      final allResults = await downloader.transfers.getOrStartAll([
        task1,
        task2,
      ]);
      expect(allResults.length, equals(2));
      expect(allResults[0], equals(t1));
      expect(allResults[0].status, equals(TaskStatus.complete));
      expect(allResults[1].taskId, equals('part_2'));
    });

    test('deprecated startOrGetAll forwards to getOrStartAll', () async {
      final task1 = DownloadTask(
        taskId: 'dep_part_1',
        url: 'https://example.com/dp1.bin',
        filename: 'dp1.bin',
      );
      final task2 = DownloadTask(
        taskId: 'dep_part_2',
        url: 'https://example.com/dp2.bin',
        filename: 'dp2.bin',
      );

      final t1 = await downloader.transfers.start(task1);
      t1.updateStatus(TaskStatusUpdate(task1, TaskStatus.complete));

      // ignore: deprecated_member_use_from_same_package
      final allResults = await downloader.transfers.startOrGetAll([
        task1,
        task2,
      ]);
      expect(allResults.length, equals(2));
      expect(allResults[0], equals(t1));
      expect(allResults[1].taskId, equals('dep_part_2'));
    });

    test(
      'start and startAll automatically ensure providesStatusUpdates',
      () async {
        final task = DownloadTask(
          taskId: 'progress_only_task',
          url: 'https://example.com/test.bin',
          filename: 'test.bin',
          updates: Updates.progress,
        );
        final transfer = await downloader.transfers.start(task);
        expect(transfer.task.updates, equals(Updates.statusAndProgress));
        expect(transfer.task.providesStatusUpdates, isTrue);
        expect(transfer.task.providesProgressUpdates, isTrue);

        final batchTask = DownloadTask(
          taskId: 'none_task',
          url: 'https://example.com/none.bin',
          filename: 'none.bin',
          updates: Updates.none,
        );
        final batchTransfers = await downloader.transfers.startAll([batchTask]);
        expect(batchTransfers.first.task.updates, equals(Updates.status));
        expect(batchTransfers.first.task.providesStatusUpdates, isTrue);
      },
    );
  });

  group('Transfer Collections & transfers.notifier', () {
    late FileDownloader downloader;

    setUp(() {
      downloader = FileDownloader.scoped('queries_test');
    });

    test(
      'active, completed, and notifier react to state transitions',
      () async {
        var notifyCount = 0;
        downloader.transfers.notifier.addListener(() {
          notifyCount++;
        });

        final task1 = DownloadTask(
          taskId: 'q_1',
          url: 'https://example.com/1.bin',
          filename: '1.bin',
        );
        final task2 = DownloadTask(
          taskId: 'q_2',
          url: 'https://example.com/2.bin',
          filename: '2.bin',
        );

        final transfer1 = await downloader.transfers.start(task1);
        final transfer2 = await downloader.transfers.start(task2);

        expect(downloader.transfers.all().length, equals(2));
        expect(downloader.transfers.active().length, equals(2));
        expect(downloader.transfers.completed().length, equals(0));

        // Transition transfer 1 to complete
        transfer1.updateStatus(
          TaskStatusUpdate(transfer1.task, TaskStatus.complete),
        );
        expect(downloader.transfers.active().length, equals(1));
        expect(downloader.transfers.completed().length, equals(1));
        expect(downloader.transfers.completed().first.taskId, equals('q_1'));

        // Transition transfer 2 to failed
        transfer2.updateStatus(
          TaskStatusUpdate(transfer2.task, TaskStatus.failed),
        );
        expect(downloader.transfers.active().length, equals(0));
        expect(downloader.transfers.completed().length, equals(1));

        expect(notifyCount, greaterThan(0));
      },
    );

    test('clear removes transfers and resets notifier', () async {
      final task = DownloadTask(
        taskId: 'clr_1',
        url: 'https://example.com/c1.bin',
        filename: 'c1.bin',
      );
      await downloader.transfers.start(task);
      expect(downloader.transfers.all(), isNotEmpty);
      expect(downloader.transfers.notifier.value, isNotEmpty);

      await downloader.transfers.clear();
      expect(downloader.transfers.all(), isEmpty);
      expect(downloader.transfers.notifier.value, isEmpty);
    });
  });

  group('TransferHint & Smart Task Tuning on Task', () {
    test('TransferHint tuning in Task constructors', () {
      final userTask = DownloadTask(
        url: 'https://example.com/user.bin',
        filename: 'user.bin',
        transferHints: {TransferHint.userInitiated},
      );
      expect(userTask.priority, equals(0));
      expect(userTask.allowPause, isTrue);

      final lowTask = DownloadTask(
        url: 'https://example.com/low.bin',
        filename: 'low.bin',
        transferHints: {TransferHint.lowPriority},
      );
      expect(lowTask.priority, equals(10));

      final uploadTask = UploadTask(
        url: 'https://example.com/upload',
        filename: 'upload.bin',
        transferHints: {TransferHint.binaryUpload},
      );
      expect(uploadTask.post, equals('binary'));

      final smallTask = DownloadTask(
        url: 'https://example.com/small.bin',
        filename: 'small.bin',
        updates: Updates.statusAndProgress,
        transferHints: {TransferHint.smallFile},
      );
      expect(smallTask.updates, equals(Updates.status));
    });

    test('TransferHint.smallFile overrides updates to Updates.status', () {
      final taskWithProgress = DownloadTask(
        url: 'https://example.com/small.bin',
        filename: 'small.bin',
        updates: Updates.statusAndProgress,
        transferHints: {TransferHint.smallFile},
      );
      expect(taskWithProgress.updates, equals(Updates.status));

      final uploadWithProgress = UploadTask(
        url: 'https://example.com/upload',
        filename: 'small.bin',
        updates: Updates.statusAndProgress,
        transferHints: {TransferHint.smallFile},
      );
      expect(uploadWithProgress.updates, equals(Updates.status));
    });

    test('C6: TransferHint userInitiated/largeFile do not crash UploadTask, DataTask, or POST DownloadTask', () {
      final binaryUpload = UploadTask(
        url: 'https://example.com/upload',
        filename: 'big.bin',
        transferHints: {
          TransferHint.userInitiated,
          TransferHint.largeFile,
          TransferHint.binaryUpload,
        },
      );
      expect(binaryUpload.allowPause, isFalse);
      expect(binaryUpload.priority, equals(0));
      expect(binaryUpload.post, equals('binary'));

      final multipartUpload = UploadTask(
        url: 'https://example.com/upload',
        filename: 'big.bin',
        transferHints: {TransferHint.userInitiated},
      );
      expect(multipartUpload.allowPause, isFalse);
      expect(multipartUpload.priority, equals(0));

      final postData = DataTask(
        url: 'https://example.com/api',
        post: 'payload',
        transferHints: {TransferHint.userInitiated},
      );
      expect(postData.allowPause, isFalse);
      expect(postData.priority, equals(0));

      final postDownload = DownloadTask(
        url: 'https://example.com/dl',
        post: 'query',
        transferHints: {TransferHint.userInitiated},
      );
      expect(postDownload.allowPause, isFalse);
      expect(postDownload.priority, equals(0));
    });

    test('C6: copyWith preserves explicit updates, allowPause, and priority overrides', () {
      final smallTask = DownloadTask(
        url: 'https://example.com/small.bin',
        filename: 'small.bin',
        transferHints: {TransferHint.smallFile},
      );
      expect(smallTask.updates, equals(Updates.status));
      expect(
        smallTask.copyWith(updates: Updates.statusAndProgress).updates,
        equals(Updates.statusAndProgress),
      );

      final userInitTask = DownloadTask(
        url: 'https://example.com/big.bin',
        filename: 'big.bin',
        transferHints: {TransferHint.userInitiated},
      );
      expect(userInitTask.allowPause, isTrue);
      expect(userInitTask.priority, equals(0));
      final copied = userInitTask.copyWith(allowPause: false, priority: 5);
      expect(copied.allowPause, isFalse);
      expect(copied.priority, equals(5));
    });
  });

  group('UI Widgets for Transfer', () {
    late FileDownloader downloader;
    late DownloadTask task;
    late Transfer transfer;

    setUp(() {
      downloader = FileDownloader.scoped('ui_ns');
      task = DownloadTask(
        url: 'https://example.com/sample.mp4',
        filename: 'sample.mp4',
        displayName: 'Sample Video',
        allowPause: true,
      );
      transfer = Transfer(task, downloader);
    });

    testWidgets(
      'TransferProgressBar renders correctly and updates reactively',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TransferProgressBar(transfer: transfer)),
          ),
        );

        expect(find.text('Enqueued'), findsOneWidget);

        // Transition to running with progress
        transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.running));
        transfer.updateProgress(
          TaskProgressUpdate(
            task,
            0.75,
            1024 * 1024,
            0.5,
            const Duration(seconds: 5),
          ),
        );
        await tester.pump();

        expect(find.text('Transferring'), findsOneWidget);
        expect(find.text('75%'), findsOneWidget);
        expect(find.text('500 kB/s'), findsOneWidget);

        // Set hold reason to waiting for Wi-Fi
        transfer.holdReasonNotifier.value = TransferHoldReason.waitingForWiFi;
        await tester.pump();
        expect(find.text('Waiting for Wi-Fi'), findsOneWidget);

        // Set hold reason to offline
        transfer.holdReasonNotifier.value = TransferHoldReason.offline;
        await tester.pump();
        expect(find.text('Waiting for network'), findsOneWidget);

        // Complete
        transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.complete));
        await tester.pump();

        expect(find.text('Complete'), findsOneWidget);
        expect(find.text('100%'), findsOneWidget);
      },
    );

    testWidgets('TransferButton updates icon based on transfer status', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TransferButton(transfer: transfer)),
        ),
      );

      // Enqueued / Running -> Pause button
      expect(find.byIcon(Icons.pause_circle_outline), findsOneWidget);

      // Paused -> Play button
      transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.paused));
      await tester.pump();
      expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);

      // Complete -> Check icon
      transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.complete));
      await tester.pump();
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
    });

    testWidgets(
      'TransferButton displays cancel icon when allowPause is false and invokes onCancel',
      (tester) async {
        final unpauseableTask = DownloadTask(
          url: 'https://example.com/unpauseable.mp4',
          allowPause: false,
        );
        final unpauseableTransfer = Transfer(unpauseableTask, downloader);
        var cancelCalled = false;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TransferButton(
                transfer: unpauseableTransfer,
                onCancel: () => cancelCalled = true,
              ),
            ),
          ),
        );

        // In enqueued / running state: should show cancel_outlined icon instead of pause
        expect(find.byIcon(Icons.pause_circle_outline), findsNothing);
        expect(find.byIcon(Icons.cancel_outlined), findsOneWidget);

        await tester.tap(find.byIcon(Icons.cancel_outlined));
        await tester.pump();
        expect(cancelCalled, isTrue);
      },
    );

    testWidgets('TransferListTile renders title, progress bar and controls', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: TransferListTile(transfer: transfer)),
        ),
      );

      expect(find.text('Sample Video'), findsOneWidget);
      expect(find.byType(TransferProgressBar), findsOneWidget);
      expect(find.byType(TransferButton), findsOneWidget);
    });

    testWidgets(
      'TransferProgressBar does not overflow under tight widths and large text scale',
      (tester) async {
        transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.running));
        transfer.updateProgress(
          TaskProgressUpdate(
            task,
            1.0,
            1024 * 1024,
            12.3,
            const Duration(seconds: 1),
          ),
        );

        for (final width in [170.0, 100.0, 80.0]) {
          await tester.pumpWidget(
            MaterialApp(
              home: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
                child: Scaffold(
                  body: SizedBox(
                    width: width,
                    child: TransferProgressBar(transfer: transfer),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.text('Transferring'), findsOneWidget);
          expect(find.text('12.3 MB/s'), findsOneWidget);
          expect(find.text('100%'), findsOneWidget);
        }

        transfer.holdReasonNotifier.value = TransferHoldReason.offline;
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('Waiting for network'), findsOneWidget);
      },
    );

    testWidgets(
      'TransferProgressBar stops indeterminate animation on canceled, failed, notFound, and paused',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TransferProgressBar(transfer: transfer)),
          ),
        );

        LinearProgressIndicator indicator() =>
            tester.widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            );

        // Enqueued without numeric progress is indeterminate (value == null)
        expect(transfer.status, equals(TaskStatus.enqueued));
        expect(indicator().value, isNull);

        // Transition directly from enqueued -> canceled must become determinate 0.0
        transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.canceled));
        await tester.pump();
        expect(find.text('Canceled'), findsOneWidget);
        expect(indicator().value, equals(0.0));
        expect(transfer.progress, equals(0.0));

        // Transition directly from enqueued -> failed or notFound becomes determinate 0.0
        for (final status in [TaskStatus.failed, TaskStatus.notFound]) {
          final t = Transfer(task, downloader);
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(body: TransferProgressBar(transfer: t)),
            ),
          );
          expect(indicator().value, isNull);
          t.updateStatus(TaskStatusUpdate(task, status));
          await tester.pump();
          expect(indicator().value, equals(0.0));
          expect(t.progress, equals(0.0));
        }

        // Transition running (50%) -> canceled resets bar to 0.0 and hides percentage
        final active = Transfer(task, downloader);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: TransferProgressBar(transfer: active)),
          ),
        );
        active.updateStatus(TaskStatusUpdate(task, TaskStatus.running));
        active.updateProgress(
          TaskProgressUpdate(
            task,
            0.5,
            1024 * 1024,
            1.0,
            const Duration(seconds: 2),
          ),
        );
        await tester.pump();
        expect(indicator().value, equals(0.5));
        expect(find.text('50%'), findsOneWidget);

        active.updateStatus(TaskStatusUpdate(task, TaskStatus.canceled));
        await tester.pump();
        expect(find.text('Canceled'), findsOneWidget);
        expect(find.text('50%'), findsNothing);
        expect(indicator().value, equals(0.0));
      },
    );

    testWidgets(
      'TransferButton aligns all status icons consistently near the right edge',
      (tester) async {
        final completeT = Transfer(
          task.copyWith(taskId: 'align_complete'),
          downloader,
          TaskStatus.complete,
        );
        final notFoundT = Transfer(
          task.copyWith(taskId: 'align_notFound'),
          downloader,
          TaskStatus.notFound,
        );
        final failedT = Transfer(
          task.copyWith(taskId: 'align_failed'),
          downloader,
          TaskStatus.failed,
        );
        final canceledT = Transfer(
          task.copyWith(taskId: 'align_canceled'),
          downloader,
          TaskStatus.canceled,
        );
        final pausedT = Transfer(
          task.copyWith(taskId: 'align_paused'),
          downloader,
          TaskStatus.paused,
        );
        final runningT = Transfer(
          task.copyWith(taskId: 'align_running'),
          downloader,
          TaskStatus.running,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                child: Column(
                  children: [
                    TransferListTile(
                      transfer: completeT,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: notFoundT,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: failedT,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: canceledT,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: pausedT,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: runningT,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final checkX = tester.getCenter(find.byIcon(Icons.check_circle)).dx;
        final refreshCenters = tester
            .widgetList<Icon>(find.byIcon(Icons.refresh))
            .toList();
        expect(refreshCenters, hasLength(3));
        expect(find.byIcon(Icons.replay), findsNothing);
        final notFoundX = tester.getCenter(find.byIcon(Icons.refresh).at(0)).dx;
        final failedX = tester.getCenter(find.byIcon(Icons.refresh).at(1)).dx;
        final canceledX = tester.getCenter(find.byIcon(Icons.refresh).at(2)).dx;
        final pausedX = tester
            .getCenter(find.byIcon(Icons.play_circle_outline))
            .dx;
        final runningX = tester
            .getCenter(find.byIcon(Icons.pause_circle_outline))
            .dx;

        expect(notFoundX, equals(checkX));
        expect(failedX, equals(checkX));
        expect(canceledX, equals(checkX));
        expect(pausedX, equals(checkX));
        expect(runningX, equals(checkX));

        // Each 24px icon inside 4px padding sits 16px from the 400px right edge.
        expect(checkX, closeTo(400.0 - 16.0, 0.01));
      },
    );

    testWidgets(
      'showRetryButton: false hides retry icon on failed, notFound, and canceled while preserving progress bar width',
      (tester) async {
        final completeT = Transfer(
          task.copyWith(taskId: 'hide_complete'),
          downloader,
          TaskStatus.complete,
        );
        final failedT = Transfer(
          task.copyWith(taskId: 'hide_failed'),
          downloader,
          TaskStatus.failed,
        );
        final notFoundT = Transfer(
          task.copyWith(taskId: 'hide_notFound'),
          downloader,
          TaskStatus.notFound,
        );
        final canceledT = Transfer(
          task.copyWith(taskId: 'hide_canceled'),
          downloader,
          TaskStatus.canceled,
        );
        final pausedT = Transfer(
          task.copyWith(taskId: 'hide_paused'),
          downloader,
          TaskStatus.paused,
        );
        final runningT = Transfer(
          task.copyWith(taskId: 'hide_running'),
          downloader,
          TaskStatus.running,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                child: Column(
                  children: [
                    TransferListTile(
                      transfer: completeT,
                      showRetryButton: false,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: failedT,
                      showRetryButton: false,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: notFoundT,
                      showRetryButton: false,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: canceledT,
                      showRetryButton: false,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: pausedT,
                      showRetryButton: false,
                      contentPadding: EdgeInsets.zero,
                    ),
                    TransferListTile(
                      transfer: runningT,
                      showRetryButton: false,
                      contentPadding: EdgeInsets.zero,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byIcon(Icons.refresh), findsNothing);
        expect(find.byIcon(Icons.replay), findsNothing);
        expect(find.byIcon(Icons.check_circle), findsOneWidget);
        expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);
        expect(find.byIcon(Icons.pause_circle_outline), findsOneWidget);
        // Only paused + running have interactive IconButtons when retry is hidden.
        expect(find.byType(IconButton), findsNWidgets(2));

        final bars = tester
            .widgetList<TransferProgressBar>(find.byType(TransferProgressBar))
            .toList();
        expect(bars, hasLength(6));
        final firstWidth = tester
            .getSize(find.byType(TransferProgressBar).at(0))
            .width;
        for (var i = 1; i < bars.length; i++) {
          expect(
            tester.getSize(find.byType(TransferProgressBar).at(i)).width,
            equals(firstWidth),
          );
        }
      },
    );

    testWidgets(
      'TransferListTile does not overflow inside padded Card at 402px width',
      (tester) async {
        transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.running));
        transfer.updateProgress(
          TaskProgressUpdate(
            task,
            1.0,
            1024 * 1024,
            12.3,
            const Duration(seconds: 1),
          ),
        );

        for (final padding in <EdgeInsetsGeometry?>[null, EdgeInsets.zero]) {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 402.0,
                  child: Padding(
                    padding: const EdgeInsets.all(16.0),
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16.0),
                        child: TransferListTile(
                          transfer: transfer,
                          contentPadding: padding,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(find.text('Transferring'), findsOneWidget);
          expect(find.text('12.3 MB/s'), findsOneWidget);
          expect(find.text('100%'), findsOneWidget);
        }
      },
    );
  });

  group('Issue 3: Transfer.resume() and allowCellular() fallbacks', () {
    test('resume() on a failed task with allowPause: true falls back to enqueue and resets retriesRemaining', () async {
      final task = DownloadTask(
        url: 'https://example.com/fail.mp4',
        allowPause: true,
        retries: 3,
      ).copyWith(retriesRemaining: 0);
      final transfer = Transfer(task, null, TaskStatus.failed);

      expect(await FileDownloader().taskCanResume(task), isFalse);
      final success = await transfer.resume();

      expect(success, isTrue);
      expect(transfer.task.retriesRemaining, equals(3));
      expect(transfer.holdReason, equals(TransferHoldReason.none));
    });

    test(
      'resume() on a paused task with valid resume data calls resume',
      () async {
        final task = DownloadTask(
          url: 'https://example.com/paused.mp4',
          allowPause: true,
        );
        await testStorage.storeResumeData(ResumeData(task, 'resume-token-xyz'));
        final transfer = Transfer(task, null, TaskStatus.paused);

        expect(await FileDownloader().taskCanResume(task), isTrue);
        final success = await transfer.resume();

        expect(success, isTrue);
        expect(transfer.holdReason, equals(TransferHoldReason.none));
      },
    );

    test('allowCellular() on unstarted task without resume data falls back to enqueue and clears requiresWiFi', () async {
      final task = DownloadTask(
        url: 'https://example.com/cellular.mp4',
        allowPause: true,
        requiresWiFi: true,
      );
      final transfer = Transfer(
        task,
        null,
        TaskStatus.enqueued,
        null,
        null,
        TransferHoldReason.waitingForWiFi,
      );

      expect(transfer.isWaitingForWiFi, isTrue);
      expect(transfer.task.requiresWiFi, isTrue);

      final success = await transfer.allowCellular();

      expect(success, isTrue);
      expect(transfer.task.requiresWiFi, isFalse);
      expect(transfer.holdReason, equals(TransferHoldReason.none));
    });

    test('allowCellular() on paused task with resume data calls resume and clears requiresWiFi', () async {
      final task = DownloadTask(
        url: 'https://example.com/cellular_paused.mp4',
        allowPause: true,
        requiresWiFi: true,
      );
      await testStorage.storeResumeData(ResumeData(task, 'resume-token-abc'));
      final transfer = Transfer(
        task,
        null,
        TaskStatus.paused,
        0.5,
        null,
        TransferHoldReason.waitingForWiFi,
      );

      final success = await transfer.allowCellular();

      expect(success, isTrue);
      expect(transfer.task.requiresWiFi, isFalse);
      expect(transfer.holdReason, equals(TransferHoldReason.none));
    });

    test('allowCellular() does not deadlock when task was enqueued with allowPause: true', () async {
      FileDownloader().isWiFi = false;
      final task = DownloadTask(
        url: 'https://example.com/wifi_enqueued.mp4',
        allowPause: true,
        requiresWiFi: true,
      );
      final transfer = await FileDownloader().transfers.start(task);
      expect(transfer.isWaitingForWiFi, isTrue);

      final success = await transfer.allowCellular().timeout(
        const Duration(seconds: 2),
      );
      expect(success, isTrue);
      expect(transfer.task.requiresWiFi, isFalse);
      expect(transfer.holdReason, equals(TransferHoldReason.none));

      FileDownloader().isWiFi = true;
    });

    test('resume() does not deadlock when task with allowPause: true is waitingToRetry and removes retry entry', () async {
      FileDownloader().downloaderForTesting.handlesRetriesNativelyForTesting =
          false;
      addTearDown(
        () =>
            FileDownloader()
                    .downloaderForTesting
                    .handlesRetriesNativelyForTesting =
                null,
      );
      final task = DownloadTask(
        taskId: 'c1_retry_task',
        url: 'https://example.com/retry_deadlock.mp4',
        allowPause: true,
        retries: 2,
      );
      final transfer = await FileDownloader().transfers.start(task);
      FileDownloader().downloaderForTesting.processStatusUpdate(
        TaskStatusUpdate(
          task,
          TaskStatus.failed,
          TaskConnectionException('Connection lost'),
        ),
      );
      await pumpEventQueue();
      expect(transfer.status, equals(TaskStatus.waitingToRetry));
      expect(
        FileDownloader().downloaderForTesting.tasksWaitingToRetry,
        contains(task),
      );

      final success = await transfer.resume().timeout(
        const Duration(seconds: 2),
      );
      expect(success, isTrue);
      expect(
        FileDownloader().downloaderForTesting.tasksWaitingToRetry,
        isNot(contains(task)),
      );
    });
  });

  group('Issue 4: Renewable _resultCompleter on retries & re-enqueue', () {
    test('result completer completes on failure and resets on retry and completes on success', () async {
      final task = DownloadTask(url: 'https://example.com/retry.mp4');
      final transfer = Transfer(task);

      // Transition to failed
      transfer.updateStatus(
        TaskStatusUpdate(
          task,
          TaskStatus.failed,
          TaskException('Network down'),
        ),
      );
      expect(transfer.status, equals(TaskStatus.failed));
      final failResult = await transfer.result;
      expect(failResult.status, equals(TaskStatus.failed));
      expect(failResult.exception?.description, equals('Network down'));

      // Retry: call resume(), which resets _resultCompleter
      await transfer.resume();

      // Verify that result is now pending (not immediately completed with the old failure)
      var newResultCompleted = false;
      transfer.result.then((_) => newResultCompleted = true);
      await pumpEventQueue();
      expect(newResultCompleted, isFalse);

      // Receive running and complete status
      transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.running));
      transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.complete));

      final successResult = await transfer.result;
      expect(successResult.status, equals(TaskStatus.complete));
      expect(newResultCompleted, isTrue);
    });

    test('result completer resets when enqueued status arrives after reaching a final state', () async {
      final task = DownloadTask(url: 'https://example.com/retry2.mp4');
      final transfer = Transfer(task, null, TaskStatus.canceled);

      expect(transfer.status, equals(TaskStatus.canceled));
      final cancelResult = await transfer.result;
      expect(cancelResult.status, equals(TaskStatus.canceled));

      // External re-enqueue (without calling transfer.resume directly)
      transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.enqueued));

      var pending = true;
      transfer.result.then((_) => pending = false);
      await pumpEventQueue();
      expect(pending, isTrue);

      transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.complete));
      final completeResult = await transfer.result;
      expect(completeResult.status, equals(TaskStatus.complete));
      expect(pending, isFalse);
    });
  });

  group(
    'Issue 5: Suggested filename and DataTask handling in transfer.file',
    () {
      test(
        'transfer.file resolves to server-suggested filename on completion',
        () async {
          final initialTask = DownloadTask(
            url: 'https://example.com/download?id=123',
            transferHints: {TransferHint.useSuggestedFilename},
          );
          expect(initialTask.filename, equals(DownloadTask.suggestedFilename));

          final transfer = Transfer(initialTask);

          // Server discovers suggested filename 'actual_report.pdf'
          final completedTask = initialTask.copyWith(
            filename: 'actual_report.pdf',
          );
          transfer.updateStatus(
            TaskStatusUpdate(completedTask, TaskStatus.complete),
          );

          // Assert transfer.task is updated
          expect(transfer.task.filename, equals('actual_report.pdf'));

          final file = await transfer.file;
          expect(file.path.endsWith('actual_report.pdf'), isTrue);
        },
      );

      test(
        'transfer.file throws TaskException when called on DataTask',
        () async {
          final dataTask = DataTask(url: 'https://example.com/api/data');
          final transfer = Transfer(dataTask);

          transfer.updateStatus(
            TaskStatusUpdate(
              dataTask,
              TaskStatus.complete,
              null,
              '{"status":"ok"}',
            ),
          );

          expect(await transfer.responseBody, equals('{"status":"ok"}'));
          expect(
            () => transfer.file,
            throwsA(
              isA<TaskException>().having(
                (e) => e.description,
                'description',
                contains('DataTask does not produce a file on disk'),
              ),
            ),
          );
        },
      );
    },
  );

  group('Issue 6: Transfers remove, clear, and dispose lifecycle', () {
    test(
      'remove() evicts and disposes the transfer and updates notifier',
      () async {
        final task = DownloadTask(
          taskId: 'rem_1',
          url: 'https://example.com/rem.bin',
        );
        final transfer = await FileDownloader().transfers.start(task);

        expect(FileDownloader().transfers.forId('rem_1'), isNotNull);
        expect(
          FileDownloader().transfers.notifier.value.any(
            (t) => t.taskId == 'rem_1',
          ),
          isTrue,
        );

        final removed = FileDownloader().transfers.remove('rem_1');

        expect(removed, equals(transfer));
        expect(FileDownloader().transfers.forId('rem_1'), isNull);
        expect(
          FileDownloader().transfers.notifier.value.any(
            (t) => t.taskId == 'rem_1',
          ),
          isFalse,
        );

        // Verifying disposal: modifying a disposed ValueNotifier throws FlutterError
        expect(
          () => transfer.statusNotifier.value = TaskStatus.complete,
          throwsFlutterError,
        );
      },
    );

    test('remove() with dispose: false evicts without disposing', () async {
      final task = DownloadTask(
        taskId: 'rem_2',
        url: 'https://example.com/rem2.bin',
      );
      final transfer = await FileDownloader().transfers.start(task);

      final removed = FileDownloader().transfers.remove(
        'rem_2',
        dispose: false,
      );

      expect(removed, equals(transfer));
      expect(FileDownloader().transfers.forId('rem_2'), isNull);

      // Not disposed, so ValueNotifier is still valid
      transfer.statusNotifier.value = TaskStatus.complete;
      expect(transfer.status, equals(TaskStatus.complete));
      transfer.dispose();
    });

    test('clear() disposes all managed transfers', () async {
      final task1 = DownloadTask(
        taskId: 'clr_a',
        url: 'https://example.com/a.bin',
      );
      final task2 = DownloadTask(
        taskId: 'clr_b',
        url: 'https://example.com/b.bin',
      );
      final t1 = await FileDownloader().transfers.start(task1);
      final t2 = await FileDownloader().transfers.start(task2);

      await FileDownloader().transfers.clear();

      expect(FileDownloader().transfers.all(), isEmpty);
      expect(FileDownloader().transfers.notifier.value, isEmpty);

      expect(
        () => t1.statusNotifier.value = TaskStatus.complete,
        throwsFlutterError,
      );
      expect(
        () => t2.statusNotifier.value = TaskStatus.complete,
        throwsFlutterError,
      );
    });
  });

  group('Issue 7: Group callback multiplexing', () {
    test('both FileDownloader.registerCallbacks and transfers.start receive updates (registered before)', () async {
      const customGroup = 'test_group_multiplex';
      final task = DownloadTask(
        taskId: 'mux_1',
        url: 'https://example.com/mux.bin',
        group: customGroup,
        updates: Updates.statusAndProgress,
      );

      final customStatusUpdates = <TaskStatusUpdate>[];
      final customProgressUpdates = <TaskProgressUpdate>[];

      // 1. Register user callback first
      FileDownloader().registerCallbacks(
        group: customGroup,
        taskStatusCallback: (update) => customStatusUpdates.add(update),
        taskProgressCallback: (update) => customProgressUpdates.add(update),
      );

      // 2. Start transfer via transfers
      final transfer = await FileDownloader().transfers.start(task);

      // 3. Fire status and progress update via processStatusUpdate / processProgressUpdate
      final statusUpdate = TaskStatusUpdate(task, TaskStatus.running);
      final progressUpdate = TaskProgressUpdate(task, 0.42);

      FileDownloader().downloaderForTesting.processStatusUpdate(statusUpdate);
      FileDownloader().downloaderForTesting.processProgressUpdate(
        progressUpdate,
      );

      // Verify transfers handle received the updates
      expect(transfer.status, equals(TaskStatus.running));
      expect(transfer.progress, equals(0.42));

      // Verify custom callback received the updates
      expect(
        customStatusUpdates.map((u) => u.status),
        contains(TaskStatus.running),
      );
      expect(customProgressUpdates.map((u) => u.progress), contains(0.42));

      // Cleanup
      await FileDownloader().transfers.clear();
      FileDownloader().unregisterCallbacks(group: customGroup);
    });

    test('registerCallbacks called after transfers.start also preserves both callbacks', () async {
      const customGroup = 'test_group_multiplex_after';
      final task = DownloadTask(
        taskId: 'mux_2',
        url: 'https://example.com/mux2.bin',
        group: customGroup,
      );

      // 1. Start transfer via transfers first
      final transfer = await FileDownloader().transfers.start(task);

      // 2. Register user callback second
      final customStatusUpdates = <TaskStatusUpdate>[];
      FileDownloader().registerCallbacks(
        group: customGroup,
        taskStatusCallback: (update) => customStatusUpdates.add(update),
      );

      // 3. Fire status update
      final statusUpdate = TaskStatusUpdate(task, TaskStatus.running);
      FileDownloader().downloaderForTesting.processStatusUpdate(statusUpdate);

      // Both received the status
      expect(transfer.status, equals(TaskStatus.running));
      expect(
        customStatusUpdates.map((u) => u.status),
        contains(TaskStatus.running),
      );

      // Cleanup
      await FileDownloader().transfers.clear();
      FileDownloader().unregisterCallbacks(group: customGroup);
    });

    test('updates stream receives all updates when task is tracked and no user callbacks registered (issue #727)', () async {
      const customGroup = 'test_group_tracked_updates';
      await FileDownloader().trackTasksInGroup(customGroup);

      final task = DownloadTask(
        taskId: 'tracked_updates_task',
        url: 'https://example.com/tracked.bin',
        group: customGroup,
      );

      final streamUpdates = <TaskStatus>[];
      final subscription = FileDownloader().updates.listen((update) {
        if (update is TaskStatusUpdate && update.task.taskId == task.taskId) {
          streamUpdates.add(update.status);
        }
      });

      final enqueued = await FileDownloader().enqueue(task);
      expect(enqueued, isTrue);

      final enqueuedUpdate = TaskStatusUpdate(task, TaskStatus.enqueued);
      final runningUpdate = TaskStatusUpdate(task, TaskStatus.running);
      final completeUpdate = TaskStatusUpdate(task, TaskStatus.complete);

      FileDownloader().downloaderForTesting.processStatusUpdate(enqueuedUpdate);
      await Future.delayed(const Duration(milliseconds: 50));
      FileDownloader().downloaderForTesting.processStatusUpdate(runningUpdate);
      await Future.delayed(const Duration(milliseconds: 50));
      FileDownloader().downloaderForTesting.processStatusUpdate(completeUpdate);
      await Future.delayed(const Duration(milliseconds: 50));

      expect(
        streamUpdates,
        containsAllInOrder([
          TaskStatus.enqueued,
          TaskStatus.running,
          TaskStatus.complete,
        ]),
      );

      await subscription.cancel();
      FileDownloader().downloaderForTesting.trackedGroups.remove(customGroup);
      await FileDownloader().transfers.clear();
    });

    test(
      'unregisterCallbacks by callback reference successfully removes callback',
      () async {
        const customGroup = 'test_group_unregister_ref';
        final statusUpdates = <TaskStatusUpdate>[];
        void onStatus(TaskStatusUpdate update) => statusUpdates.add(update);

        FileDownloader().registerCallbacks(
          group: customGroup,
          taskStatusCallback: onStatus,
        );

        final task = DownloadTask(
          taskId: 'unreg_task',
          url: 'https://example.com/unreg.bin',
          group: customGroup,
        );

        // Verify callback works
        FileDownloader().downloaderForTesting.processStatusUpdate(
          TaskStatusUpdate(task, TaskStatus.running),
        );
        expect(statusUpdates.length, equals(1));

        // Unregister specific callback reference
        FileDownloader().unregisterCallbacks(
          group: customGroup,
          callback: onStatus,
        );

        // Verify callback no longer receives updates
        FileDownloader().downloaderForTesting.processStatusUpdate(
          TaskStatusUpdate(task, TaskStatus.complete),
        );
        expect(statusUpdates.length, equals(1));

        FileDownloader().unregisterCallbacks(group: customGroup);
      },
    );

    test('H8: root cancelAll/pauseAll cover all groups and scoped trackTasks/pauseAll/resumeAll honor namespace isolation', () async {
      final downloader = FileDownloader().downloaderForTesting;

      // 1. Root cancelAll() includes tasksWaitingToRetry in non-default groups
      final waitingCustomTask = DownloadTask(
        taskId: 'h8_waiting_custom',
        url: 'https://example.com/w.bin',
        group: 'non_default_group',
      );
      downloader.tasksWaitingToRetry.add(waitingCustomTask);
      await FileDownloader().cancelAll();
      expect(
        downloader.tasksWaitingToRetry,
        isNot(contains(waitingCustomTask)),
      );

      // 2. Scoped trackTasks() tracks all groups under '$namespace.' prefix
      final scoped = FileDownloader.scoped('ns_h8');
      await scoped.trackTasks(markDownloadedComplete: false);
      expect(downloader.isTrackingTasks, isTrue);
      expect(downloader.isGroupTracked('ns_h8.default'), isTrue);
      expect(downloader.isGroupTracked('ns_h8.models'), isTrue);
      expect(downloader.isGroupTracked('other.models'), isFalse);

      // 3. Scoped resumeAll(tasks:) and resumeAll() do not assert and isolate namespace
      final t1 = DownloadTask(
        taskId: 'h8_p1',
        url: 'https://example.com/p1.bin',
        group: 'models',
        allowPause: true,
      );
      final t2 = DownloadTask(
        taskId: 'h8_p2',
        url: 'https://example.com/p2.bin',
        group: 'ns_other.models',
        allowPause: true,
      );
      final namespacedT1 = scoped.withNamespacedGroup(t1) as DownloadTask;
      await testStorage.storePausedTask(namespacedT1);
      await testStorage.storePausedTask(t2);
      await testStorage.storeResumeData(
        ResumeData(namespacedT1, 'resume-1', 10),
      );
      await testStorage.storeResumeData(ResumeData(t2, 'resume-2', 10));

      final resumedAll = await scoped.resumeAll();
      expect(resumedAll.map((t) => t.taskId), equals(['h8_p1']));
      expect(resumedAll.first.group, equals('models'));

      // Re-store t1 and test explicit resumeAll(tasks: [t1])
      await testStorage.storePausedTask(namespacedT1);
      await testStorage.storeResumeData(
        ResumeData(namespacedT1, 'resume-1', 10),
      );
      final resumedExplicit = await scoped.resumeAll(tasks: [t1]);
      expect(resumedExplicit.map((t) => t.taskId), equals(['h8_p1']));

      // Scoped pauseAll(tasks: [t1]) and pauseAll() do not throw AssertionError
      expect(await scoped.pauseAll(tasks: [t1]), isEmpty);
      expect(await scoped.pauseAll(), isEmpty);

      // Cleanup
      await testStorage.removePausedTask(null);
      await testStorage.removeResumeData(null);
    });

    test('H9: Transfers skips progress rebuilds, fails on enqueue false, and isolates notification/DB lookups by namespace', () async {
      final scopedA = FileDownloader.scoped('ns_h9_a');
      final scopedB = FileDownloader.scoped('ns_h9_b');

      // 1. Progress updates do not trigger transfersNotifier rebuilds
      final t1 = DownloadTask(
        taskId: 'h9_progress_1',
        url: 'https://example.com/h9_1.bin',
        updates: Updates.statusAndProgress,
      );
      final transfer1 = await scopedA.transfers.start(t1);
      var listNotifications = 0;
      void onListChanged() => listNotifications++;
      scopedA.transfers.notifier.addListener(onListChanged);
      final namespacedT1 = scopedA.withNamespacedGroup(t1);
      FileDownloader().downloaderForTesting.processProgressUpdate(
        TaskProgressUpdate(namespacedT1, 0.5),
      );
      expect(transfer1.progress, equals(0.5));
      expect(listNotifications, equals(0));
      scopedA.transfers.notifier.removeListener(onListChanged);

      // 2. start() marks transfer failed when enqueue returns false (e.g. non-HTTP URL)
      final badTask = DownloadTask(
        taskId: 'h9_bad_enqueue',
        url: 'ftp://invalid.example.com/file.bin',
      );
      final badTransfer = await scopedA.transfers.start(badTask);
      expect(badTransfer.status, equals(TaskStatus.failed));

      // 3. notificationConfigForTask respects namespace
      scopedA.configureNotificationForGroup(
        'audio',
        running: const TaskNotification('Downloading audio', ''),
      );
      final audioTask = DownloadTask(
        taskId: 'h9_audio',
        url: 'https://example.com/a.mp3',
        group: 'audio',
      );
      final notifConfig = scopedA.notificationConfigForTask(audioTask);
      expect(notifConfig?.running?.title, equals('Downloading audio'));

      // 4. _findExistingInDatabase does not leak across namespaces
      await FileDownloader().trackTasks(markDownloadedComplete: false);
      final foreignTask = DownloadTask(
        taskId: 'h9_shared_id',
        url: 'https://example.com/foreign.bin',
        group: 'models',
      );
      await testStorage.storeTaskRecord(
        TaskRecord(
          scopedB.withNamespacedGroup(foreignTask),
          TaskStatus.complete,
          1.0,
          100,
        ),
      );
      // Root (un-namespaced) record in 'models' should also not match scopedA's 'models'
      await testStorage.storeTaskRecord(
        TaskRecord(
          foreignTask.copyWith(taskId: 'h9_root_id'),
          TaskStatus.complete,
          1.0,
          100,
        ),
      );

      final missed = await scopedA.transfers.getOrStart(
        DownloadTask(
          taskId: 'h9_shared_id',
          url: 'https://example.com/foreign.bin',
          group: 'models',
        ),
      );
      expect(missed.status, equals(TaskStatus.enqueued));

      await scopedA.transfers.clear();
      await scopedB.transfers.clear();
    });

    test('H10: stall watchdog only runs while running, waits for pause before resume, and cancels on dispose', () async {
      final task = DownloadTask(
        taskId: 'h10_stall_task',
        url: 'https://example.com/stall.bin',
        allowPause: true,
        stallTimeout: const Duration(milliseconds: 100),
      );
      final transfer = await FileDownloader().transfers.start(task);
      methodCalls.clear();

      // 1. While enqueued (not running), watchdog must NOT fire
      await Future.delayed(const Duration(milliseconds: 220));
      expect(methodCalls, isEmpty);

      // 2. Store resumeData & transition to running -> watchdog should call pause,
      // wait until paused arrives, then resume
      await testStorage.storeResumeData(ResumeData(task, 'resume-h10', 42));
      FileDownloader().downloaderForTesting.processStatusUpdate(
        TaskStatusUpdate(task, TaskStatus.running),
      );

      await Future.delayed(const Duration(milliseconds: 220));
      expect(methodCalls, equals(['pause']));

      // Emit paused -> unblocks stall recovery to call resume (NativeDownloader invokes 'resume')
      FileDownloader().downloaderForTesting.processStatusUpdate(
        TaskStatusUpdate(task, TaskStatus.paused),
      );
      await Future.delayed(const Duration(milliseconds: 50));
      expect(methodCalls, equals(['pause', 'resume']));

      // 3. Disposing stops timer and guards late updates without error
      transfer.dispose();
      methodCalls.clear();
      transfer.updateStatus(TaskStatusUpdate(task, TaskStatus.running));
      transfer.updateProgress(TaskProgressUpdate(task, 0.9));
      await Future.delayed(const Duration(milliseconds: 180));
      expect(methodCalls, isEmpty);

      FileDownloader().transfers.remove(task.taskId, dispose: false);
      await testStorage.removeResumeData(null);
    });
  });
}
