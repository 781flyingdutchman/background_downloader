import 'dart:convert';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/native_downloader.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _TrackingPersistentStorage implements PersistentStorage {
  final Map<String, TaskRecord> records = {};
  final Map<String, ResumeData> resumeData = {};
  final Map<String, Task> pausedTasks = {};
  final List<String> calls = [];

  @override
  Future<void> initialize() async {}

  @override
  Future<void> storeTaskRecord(TaskRecord record) async {
    calls.add('storeTaskRecord:${record.taskId}');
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
  Future<void> storePausedTask(Task task) async {
    calls.add('storePausedTask:${task.taskId}');
    pausedTasks[task.taskId] = task;
  }

  @override
  Future<Task?> retrievePausedTask(String taskId) async {
    calls.add('retrievePausedTask:$taskId');
    return pausedTasks[taskId];
  }

  @override
  Future<List<Task>> retrieveAllPausedTasks() async {
    calls.add('retrieveAllPausedTasks');
    return pausedTasks.values.toList();
  }

  @override
  Future<void> removePausedTask(String? taskId) async {
    calls.add('removePausedTask:$taskId');
    if (taskId == null) {
      pausedTasks.clear();
    } else {
      pausedTasks.remove(taskId);
    }
  }

  @override
  Future<void> storeResumeData(ResumeData resumeData) async {
    calls.add('storeResumeData:${resumeData.taskId}');
    this.resumeData[resumeData.taskId] = resumeData;
  }

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async {
    calls.add('retrieveResumeData:$taskId');
    return resumeData[taskId];
  }

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async =>
      resumeData.values.toList();

  @override
  Future<void> removeResumeData(String? taskId) async {
    calls.add('removeResumeData:$taskId');
    if (taskId == null) {
      resumeData.clear();
    } else {
      resumeData.remove(taskId);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _TrackingPersistentStorage storage;
  final recordedCalls = <MethodCall>[];
  final nativeResumeData = <String, String>{};
  final nativePausedTasks = <String, String>{};
  final nativeActiveTasks = <String, String>{};
  var canResumeReturnValue = false;
  var resetReturnValue = 0;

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
      (MethodCall call) async {
        recordedCalls.add(call);
        switch (call.method) {
          case 'enqueue':
          case 'resume':
          case 'cancelTasksWithIds':
            return true;
          case 'taskCanResume':
            return canResumeReturnValue;
          case 'pausedTasks':
            final group = call.arguments as String?;
            return nativePausedTasks.values
                .where(
                  (raw) =>
                      group == null ||
                      Task.createFromJsonString(raw).group == group,
                )
                .toList();
          case 'allTasks':
            return nativeActiveTasks.values.toList();
          case 'getResumeData':
            return nativeResumeData[call.arguments as String];
          case 'setResumeData':
            final rd = ResumeData.fromJsonString(call.arguments as String);
            nativeResumeData[rd.taskId] = call.arguments as String;
            return true;
          case 'removeResumeData':
            final id = call.arguments as String?;
            if (id == null) {
              nativeResumeData.clear();
            } else {
              nativeResumeData.remove(id);
            }
            return null;
          case 'reset':
            return resetReturnValue;
          case 'popResumeData':
          case 'popStatusUpdates':
          case 'popProgressUpdates':
            return '{}';
          case 'platformVersion':
            return '34';
          default:
            return null;
        }
      },
    );
    storage = _TrackingPersistentStorage();
    FileDownloader(persistentStorage: storage);
  });

  setUp(() {
    storage.calls.clear();
    storage.records.clear();
    storage.resumeData.clear();
    storage.pausedTasks.clear();
    recordedCalls.clear();
    nativeResumeData.clear();
    nativePausedTasks.clear();
    nativeActiveTasks.clear();
    canResumeReturnValue = false;
    resetReturnValue = 0;
  });

  group('Native resume handling', () {
    test(
      'handlesResumeNatively is true on AndroidDownloader and IOSDownloader',
      () {
        expect(
          FileDownloader().downloaderForTesting.handlesResumeNatively,
          isTrue,
        );
        expect(AndroidDownloader().handlesResumeNatively, isTrue);
        expect(IOSDownloader().handlesResumeNatively, isTrue);
      },
    );

    test(
      'taskCanResume delegates directly to native without Dart storage',
      () async {
        final task = DownloadTask(
          taskId: 'nr-can-resume',
          url: 'https://example.com/file.bin',
          allowPause: true,
        );
        canResumeReturnValue = true;

        expect(await FileDownloader().taskCanResume(task), isTrue);
        expect(
          recordedCalls
              .where((c) => c.method == 'taskCanResume')
              .single
              .arguments,
          equals(jsonEncode(task.toJson())),
        );
        expect(
          storage.calls.where((c) => c.startsWith('retrieveResumeData')),
          isEmpty,
        );

        // Direct check on IOSDownloader as well
        recordedCalls.clear();
        canResumeReturnValue = false;
        expect(await IOSDownloader().taskCanResume(task), isFalse);
        expect(recordedCalls.map((c) => c.method), equals(['taskCanResume']));
      },
    );

    test(
      'resume invokes native resume method with task and notificationConfig',
      () async {
        final task = DownloadTask(
          taskId: 'nr-resume',
          url: 'https://example.com/file.bin',
          allowPause: true,
          notificationConfig: TaskNotificationConfig(
            running: const TaskNotification('Running', 'Body'),
          ),
        );

        final result = await FileDownloader().resume(task);
        expect(result, isTrue);

        final resumeCalls = recordedCalls
            .where((c) => c.method == 'resume')
            .toList();
        expect(resumeCalls, hasLength(1));
        expect(recordedCalls.where((c) => c.method == 'enqueue'), isEmpty);
        final args = resumeCalls.single.arguments as List;
        expect(args, hasLength(2));
        expect(args[0], equals(jsonEncode(task.toJson())));
        expect(args[1], isA<String>());
        expect(storage.calls, isEmpty);
      },
    );

    test(
      'allTasks deduplicates paused tasks also returned by native allTasks',
      () async {
        final pausedTask = DownloadTask(
          taskId: 'nr-dedup-1',
          url: 'https://example.com/1.bin',
          allowPause: true,
        );
        final activeTask = DownloadTask(
          taskId: 'nr-active-2',
          url: 'https://example.com/2.bin',
        );
        final pausedJson = jsonEncode(pausedTask.toJson());
        nativePausedTasks[pausedTask.taskId] = pausedJson;
        // Simulate paused LogicalTask returned by both native pausedTasks and allTasks
        nativeActiveTasks[pausedTask.taskId] = pausedJson;
        nativeActiveTasks[activeTask.taskId] = jsonEncode(activeTask.toJson());

        final tasks = await FileDownloader().allTasks();
        expect(
          tasks.map((t) => t.taskId).toList(),
          equals(['nr-dedup-1', 'nr-active-2']),
        );
      },
    );

    test('cancelTasksWithIds forwards all IDs to native without Dart paused interception', () async {
      final pausedTask = DownloadTask(
        taskId: 'nr-cancel-paused',
        url: 'https://example.com/p.bin',
        allowPause: true,
      );
      nativePausedTasks[pausedTask.taskId] = jsonEncode(pausedTask.toJson());

      final canceled = await FileDownloader().cancelTasksWithIds([
        pausedTask.taskId,
        'nr-cancel-active',
      ]);
      expect(canceled, isTrue);

      final cancelCalls = recordedCalls
          .where((c) => c.method == 'cancelTasksWithIds')
          .toList();
      expect(cancelCalls, hasLength(1));
      expect(
        cancelCalls.single.arguments,
        equals([pausedTask.taskId, 'nr-cancel-active']),
      );
      expect(recordedCalls.where((c) => c.method == 'pausedTasks'), isEmpty);
    });

    test(
      'reset relies on native count and does not double-count pausedTasks',
      () async {
        final pausedTask = DownloadTask(
          taskId: 'nr-reset-paused',
          url: 'https://example.com/r.bin',
          group: 'reset_grp',
          allowPause: true,
        );
        nativePausedTasks[pausedTask.taskId] = jsonEncode(pausedTask.toJson());
        resetReturnValue = 2;

        final count = await FileDownloader().reset(group: 'reset_grp');
        expect(count, equals(2));
        expect(recordedCalls.where((c) => c.method == 'pausedTasks'), isEmpty);
        expect(
          storage.calls.where((c) => c.startsWith('removePausedTask')),
          isEmpty,
        );
      },
    );

    test('retrieveLocallyStoredData does not call popResumeData or write Dart storage', () async {
      final downloader = FileDownloader().downloaderForTesting;
      downloader.retrievedLocallyStoredData = false;
      await downloader.retrieveLocallyStoredData();

      expect(recordedCalls.where((c) => c.method == 'popResumeData'), isEmpty);
      expect(
        recordedCalls.map((c) => c.method),
        equals(['popStatusUpdates', 'popProgressUpdates']),
      );
      expect(storage.calls, isEmpty);
    });

    test(
      'destroy does not call removeResumeData or clear native state',
      () async {
        final task = DownloadTask(
          taskId: 'nr-destroy-keep',
          url: 'https://example.com/keep.bin',
          allowPause: true,
        );
        final downloader = FileDownloader().downloaderForTesting;
        await downloader.setResumeData(
          ResumeData(task, '/tmp/p.tmp', 512, 'e1'),
        );
        recordedCalls.clear();

        FileDownloader().destroy();
        await Future.delayed(const Duration(milliseconds: 20));

        expect(
          recordedCalls.where((c) => c.method == 'removeResumeData'),
          isEmpty,
        );
        expect(nativeResumeData.containsKey(task.taskId), isTrue);
        // Re-init after destroy
        FileDownloader();
        await FileDownloader().ready;
      },
    );

    test(
      'getResumeData, setResumeData, and removeResumeData proxy to native',
      () async {
        final task = DownloadTask(
          taskId: 'nr-proxy',
          url: 'https://example.com/proxy.bin',
        );
        final rd = ResumeData(task, '/tmp/proxy.tmp', 1234, '"etag"');
        final downloader = FileDownloader().downloaderForTesting;

        await downloader.setResumeData(rd);
        final fetched = await downloader.getResumeData(task.taskId);
        expect(fetched, equals(rd));

        await downloader.removeResumeData(task.taskId);
        expect(await downloader.getResumeData(task.taskId), isNull);

        await downloader.setResumeData(rd);
        await downloader.removeResumeData();
        expect(await downloader.getResumeData(task.taskId), isNull);
      },
    );
  });
}
