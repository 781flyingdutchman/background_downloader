import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/base_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final class _RecordingStorage implements PersistentStorage {
  final List<TaskRecord> records = [];
  final List<Task> paused = [];
  final List<ResumeData> resume = [];
  bool removedAllRecords = false;

  @override
  (String, int) get currentDatabaseVersion => ('Recording', 1);

  @override
  Future<(String, int)> get storedDatabaseVersion async =>
      currentDatabaseVersion;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> removePausedTask(String? taskId) async {}

  @override
  Future<void> removeResumeData(String? taskId) async {}

  @override
  Future<void> removeTaskRecord(String? taskId) async {}

  @override
  Future<List<Task>> retrieveAllPausedTasks() async => paused;

  @override
  Future<List<ResumeData>> retrieveAllResumeData() async => resume;

  @override
  Future<List<TaskRecord>> retrieveAllTaskRecords() async => records;

  @override
  Future<Task?> retrievePausedTask(String taskId) async => null;

  @override
  Future<ResumeData?> retrieveResumeData(String taskId) async => null;

  @override
  Future<TaskRecord?> retrieveTaskRecord(String taskId) async => null;

  @override
  Future<void> storePausedTask(Task task) async => paused.add(task);

  @override
  Future<void> storeResumeData(ResumeData resumeData) async =>
      resume.add(resumeData);

  @override
  Future<void> storeTaskRecord(TaskRecord record) async => records.add(record);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel('com.bbflight.background_downloader');
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  const connectivityChannel = MethodChannel(
    'dev.fluttercommunity.plus/connectivity',
  );

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Map<String, Map<String, Object?>> fakeRows;
  late bool fakeMigrated;
  late bool failTaskRecordStore;
  late List<MethodCall> recordedCalls;
  late Duration storeDelay;
  late Directory tempRoot;
  late Directory supportDir;
  late Directory docsDir;

  Future<void> cleanSubDirs() async {
    for (final dir in [supportDir, docsDir]) {
      if (await dir.exists()) {
        await dir.delete(recursive: true);
      }
      await dir.create(recursive: true);
    }
  }

  setUpAll(() async {
    tempRoot = await Directory.systemTemp.createTemp('bd_native_ps_test_');
    supportDir = Directory(p.join(tempRoot.path, 'support'));
    docsDir = Directory(p.join(tempRoot.path, 'docs'));
    await cleanSubDirs();

    messenger.setMockMethodCallHandler(
      pathChannel,
      (call) async => switch (call.method) {
        'getApplicationSupportDirectory' => supportDir.path,
        'getApplicationDocumentsDirectory' => docsDir.path,
        _ => null,
      },
    );
  });

  tearDownAll(() async {
    messenger.setMockMethodCallHandler(pathChannel, null);
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  setUp(() async {
    fakeRows = {};
    fakeMigrated = true;
    failTaskRecordStore = false;
    recordedCalls = [];
    storeDelay = Duration.zero;
    LocalStorePersistentStorage.testClearCache();
    await cleanSubDirs();

    messenger.setMockMethodCallHandler(
      connectivityChannel,
      (call) async => ['wifi'],
    );

    messenger.setMockMethodCallHandler(methodChannel, (call) async {
      recordedCalls.add(call);
      switch (call.method) {
        case 'taskRecordStore':
          if (storeDelay > Duration.zero) {
            await Future<void>.delayed(storeDelay);
          }
          if (failTaskRecordStore) {
            return false;
          }
          final args = call.arguments as List<dynamic>;
          final taskId = args[0] as String;
          fakeRows[taskId] = {
            'taskId': taskId,
            'group': args[1] as String,
            'status': args[2] as int,
            'creationTime': args[5] as int,
            'json': args[6] as String,
          };
          return true;

        case 'taskRecordGet':
          final taskId = call.arguments as String;
          return fakeRows[taskId]?['json'] as String?;

        case 'taskRecordGetAll':
          final args = call.arguments as List<dynamic>;
          final group = args[0] as String?;
          final statusOrdinal = args[1] as int?;
          final matching =
              fakeRows.values
                  .where(
                    (row) =>
                        (group == null || row['group'] == group) &&
                        (statusOrdinal == null ||
                            row['status'] == statusOrdinal),
                  )
                  .toList()
                ..sort(
                  (a, b) => (b['creationTime'] as int).compareTo(
                    a['creationTime'] as int,
                  ),
                );
          return [for (final row in matching) row['json'] as String];

        case 'taskRecordDelete':
          final args = call.arguments as List<dynamic>;
          final taskId = args[0] as String?;
          final group = args[1] as String?;
          final taskIds = (args[2] as List<dynamic>?)?.cast<String>();
          if (taskIds != null) {
            for (final id in taskIds) {
              fakeRows.remove(id);
            }
          } else if (taskId != null) {
            fakeRows.remove(taskId);
          } else if (group != null) {
            fakeRows.removeWhere((_, row) => row['group'] == group);
          } else {
            fakeRows.clear();
          }
          return true;

        case 'taskRecordVersion':
          return ['NativeSqlite', 1, fakeMigrated];

        case 'taskRecordSetMigrated':
          fakeMigrated = call.arguments as bool;
          return true;

        case 'pausedTasks':
          return <dynamic>[];

        case 'popStatusUpdates':
        case 'popProgressUpdates':
          return '{}';

        default:
          return null;
      }
    });
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    LocalStorePersistentStorage.testClearCache();
    messenger.setMockMethodCallHandler(methodChannel, null);
    messenger.setMockMethodCallHandler(connectivityChannel, null);
    await cleanSubDirs();
  });

  group('defaultPersistentStorage', () {
    test('returns NativePersistentStorage on Android and iOS', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(defaultPersistentStorage(), isA<NativePersistentStorage>());

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      expect(defaultPersistentStorage(), isA<NativePersistentStorage>());
    });

    test('returns LocalStorePersistentStorage on desktop platforms', () {
      for (final platform in [
        TargetPlatform.macOS,
        TargetPlatform.linux,
        TargetPlatform.windows,
      ]) {
        debugDefaultTargetPlatformOverride = platform;
        expect(defaultPersistentStorage(), isA<LocalStorePersistentStorage>());
      }
    });
  });

  group('NativePersistentStorage CRUD and Database integration', () {
    test('stores, retrieves, filters, deletes, and handles corrupt JSON', () async {
      final storage = NativePersistentStorage();
      await storage.initialize();

      expect(await storage.storedDatabaseVersion, equals(('NativeSqlite', 1)));

      final t1 = DownloadTask(
        taskId: 'nps-1',
        url: 'https://example.com/1',
        group: 'alpha',
      );
      final t2 = DownloadTask(
        taskId: 'nps-2',
        url: 'https://example.com/2',
        group: 'beta',
      );
      final t3 = DownloadTask(
        taskId: 'nps-3',
        url: 'https://example.com/3',
        group: 'alpha',
      );

      final r1 = TaskRecord(t1, TaskStatus.complete, 1.0, 100);
      final r2 = TaskRecord(t2, TaskStatus.running, 0.5, 200);
      final r3 = TaskRecord(t3, TaskStatus.failed, -1.0, -1);

      await storage.storeTaskRecord(r1);
      await storage.storeTaskRecord(r2);
      await storage.storeTaskRecord(r3);

      expect(await storage.retrieveTaskRecord('nps-1'), equals(r1));
      expect(await storage.retrieveTaskRecord('missing'), isNull);
      expect((await storage.retrieveAllTaskRecords()).length, equals(3));

      final alphaComplete = await storage.retrieveTaskRecords(
        group: 'alpha',
        status: TaskStatus.complete,
      );
      expect(alphaComplete, equals([r1]));

      // Corrupt JSON row is ignored safely
      fakeRows['corrupt'] = {
        'taskId': 'corrupt',
        'group': 'alpha',
        'status': TaskStatus.complete.index,
        'creationTime': 0,
        'json': '{not-valid-json',
      };
      expect(await storage.retrieveTaskRecord('corrupt'), isNull);
      expect((await storage.retrieveAllTaskRecords()).length, equals(3));
      fakeRows.remove('corrupt');

      // Database accelerates filtered/batch calls onto NativePersistentStorage
      final db = Database(storage);
      try {
        expect(await db.allRecords(group: 'beta'), equals([r2]));
        expect(
          await db.allRecordsWithStatus(TaskStatus.failed, group: 'alpha'),
          equals([r3]),
        );

        await db.deleteRecordsWithIds(['nps-1', 'nps-3']);
        expect(await db.allRecords(), equals([r2]));

        await db.deleteAllRecords(group: 'beta');
        final empty = await db.allRecords();
        empty.sort((a, b) => a.taskId.compareTo(b.taskId));
        expect(empty, isEmpty);
      } finally {
        db.destroy();
      }
    });

    test(
      'initialize skips migration when unmocked channel returns null',
      () async {
        messenger.setMockMethodCallHandler(methodChannel, (call) async => null);
        final storage = NativePersistentStorage();
        await storage.initialize();
        // Should not call taskRecordSetMigrated or touch LocalStore
        expect(
          recordedCalls.where((c) => c.method == 'taskRecordSetMigrated'),
          isEmpty,
        );
      },
    );

    test('initialize marks migrated without spawning LocalStore when no legacy dirs exist', () async {
      fakeMigrated = false;
      final storage = NativePersistentStorage();
      await storage.initialize();

      expect(fakeMigrated, isTrue);
      expect(
        recordedCalls.where((c) => c.method == 'taskRecordSetMigrated'),
        hasLength(1),
      );
    });

    test(
      'initialize migrates legacy LocalStore records and removes old dirs',
      () async {
        await LocalStorePersistentStorage.testInitializeExecutor();
        final legacyTask = DownloadTask(
          taskId: 'legacy-1',
          url: 'https://example.com/legacy',
          group: 'legacyGroup',
        );
        final legacyRecord = TaskRecord(
          legacyTask,
          TaskStatus.complete,
          1.0,
          512,
        );
        await LocalStorePersistentStorage.testStoreTaskRecord(legacyRecord);

        final legacyDir = Directory(
          p.join(supportDir.path, LocalStorePersistentStorage.taskRecordsPath),
        );
        expect(await legacyDir.exists(), isTrue);

        fakeMigrated = false;
        final nativeStorage = NativePersistentStorage();
        await nativeStorage.initialize();

        expect(fakeMigrated, isTrue);
        expect(
          await nativeStorage.retrieveTaskRecord('legacy-1'),
          equals(legacyRecord),
        );
        expect(await legacyDir.exists(), isFalse);
      },
    );

    test('BasePersistentStorageMigrator migrates from nativesqlite and falls back on mobile', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final source = NativePersistentStorage();
      await source.initialize();
      final task = DownloadTask(
        taskId: 'mig-nat-1',
        url: 'https://example.com/mig',
      );
      final record = TaskRecord(task, TaskStatus.paused, 0.25, 1024);
      await source.storeTaskRecord(record);

      final target = _RecordingStorage();
      final result = await BasePersistentStorageMigrator().migrate([
        'nativesqlite',
      ], target);
      expect(result, equals('nativesqlite'));
      expect(target.records, equals([record]));
      expect(await source.retrieveAllTaskRecords(), isEmpty);

      // Re-populate native and verify local_store fallback picks it up on Android
      await source.storeTaskRecord(record);
      final target2 = _RecordingStorage();
      final fallbackResult = await BasePersistentStorageMigrator().migrate([
        'local_store',
      ], target2);
      expect(fallbackResult, equals('local_store'));
      expect(target2.records, equals([record]));
      expect(await source.retrieveAllTaskRecords(), isEmpty);
    });
  });

  group('NativeDownloader dead shim cleanup', () {
    test(
      'popUndeliveredData(resumeData) does not invoke native method channel',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final storage = _RecordingStorage();
        final db = Database(storage);
        final downloader = BaseDownloader.instance(storage, db);
        await downloader.ready;
        recordedCalls.clear();

        final popped = await downloader.popUndeliveredData(
          Undelivered.resumeData,
        );
        expect(popped, isEmpty);
        expect(
          recordedCalls.where((c) => c.method == 'popResumeData'),
          isEmpty,
        );

        downloader.destroy();
        db.destroy();
      },
    );

    test('Database reads await pending BaseDownloader tracking writes automatically', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      storeDelay = const Duration(milliseconds: 40);
      final storage = NativePersistentStorage();
      final db = Database(storage);
      final downloader = BaseDownloader.instance(storage, db);
      await downloader.ready;
      await downloader.trackTasks(null, false);

      final task = DownloadTask(
        taskId: 'flush-barrier-1',
        url: 'https://example.com/file.bin',
      );
      // Simulate rapid running -> complete transitions where expectedFileSize
      // <= 0 requires an internal recordForId before storeTaskRecord.
      downloader.processStatusUpdate(
        TaskStatusUpdate(task, TaskStatus.running),
      );
      downloader.processStatusUpdate(
        TaskStatusUpdate(task, TaskStatus.complete),
      );

      // Immediately query Database without calling flushDatabaseUpdates().
      final records = await db.allRecords();
      expect(records, hasLength(1));
      expect(records.first.taskId, equals(task.taskId));
      expect(records.first.status, equals(TaskStatus.complete));

      final byId = await db.recordForId(task.taskId);
      expect(byId?.status, equals(TaskStatus.complete));

      // M13: database update error does not break subsequent updates and flush completes
      storeDelay = Duration.zero;
      final failTask = DownloadTask(
        taskId: 'err-task',
        url: 'https://example.com/err',
      );
      final okTask = DownloadTask(
        taskId: 'ok-task',
        url: 'https://example.com/ok',
      );

      failTaskRecordStore = true;
      downloader.processStatusUpdate(
        TaskStatusUpdate(failTask, TaskStatus.complete),
      );
      await downloader.flushDatabaseUpdates();

      failTaskRecordStore = false;
      downloader.processStatusUpdate(
        TaskStatusUpdate(okTask, TaskStatus.complete),
      );
      final updatedRecords = await db.allRecords();
      expect(
        updatedRecords.map((r) => r.taskId),
        containsAll(['flush-barrier-1', 'ok-task']),
      );
      expect(updatedRecords.map((r) => r.taskId), isNot(contains('err-task')));

      downloader.destroy();
      db.destroy();
    });

    test('P1: storeTaskRecord false throws StateError and preserves legacy files on migration failure', () async {
      await LocalStorePersistentStorage.testInitializeExecutor();
      final legacyTask = DownloadTask(
        taskId: 'legacy-fail-write',
        url: 'https://example.com/legacy',
      );
      await LocalStorePersistentStorage.testStoreTaskRecord(
        TaskRecord(legacyTask, TaskStatus.complete, 1.0, 128),
      );
      final legacyDir = Directory(
        p.join(supportDir.path, LocalStorePersistentStorage.taskRecordsPath),
      );
      expect(await legacyDir.exists(), isTrue);

      fakeMigrated = false;
      failTaskRecordStore = true;
      final storage = NativePersistentStorage();
      await storage.initialize();

      // Legacy files and migration flag remain intact so next launch retries,
      // while CRUD still rejects direct failing writes.
      expect(fakeMigrated, isFalse);
      expect(await legacyDir.exists(), isTrue);
      await expectLater(
        storage.storeTaskRecord(
          TaskRecord(legacyTask, TaskStatus.complete, 1.0, 128),
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('P2/P4: migration skips corrupt LocalStore JSON and fails non-final records', () async {
      await LocalStorePersistentStorage.testInitializeExecutor();
      final runningTask = DownloadTask(
        taskId: 'legacy-running',
        url: 'https://example.com/running',
      );
      final pausedTask = DownloadTask(
        taskId: 'legacy-paused',
        url: 'https://example.com/paused',
      );
      final doneTask = DownloadTask(
        taskId: 'legacy-done',
        url: 'https://example.com/done',
      );
      await LocalStorePersistentStorage.testStoreTaskRecord(
        TaskRecord(runningTask, TaskStatus.running, 0.4, 500),
      );
      await LocalStorePersistentStorage.testStoreTaskRecord(
        TaskRecord(pausedTask, TaskStatus.paused, 0.6, 800),
      );
      await LocalStorePersistentStorage.testStoreTaskRecord(
        TaskRecord(doneTask, TaskStatus.complete, 1.0, 900),
      );

      // Inject a corrupt JSON file into the LocalStore records directory
      final legacyDir = Directory(
        p.join(supportDir.path, LocalStorePersistentStorage.taskRecordsPath),
      );
      await File(p.join(legacyDir.path, 'corrupt-doc'))
          .writeAsString('{bad json');

      fakeMigrated = false;
      final storage = NativePersistentStorage();
      await storage.initialize();

      expect(fakeMigrated, isTrue);
      expect(await legacyDir.exists(), isFalse);

      final runningMigrated = await storage.retrieveTaskRecord(
        'legacy-running',
      );
      expect(runningMigrated?.status, equals(TaskStatus.failed));
      expect(runningMigrated?.progress, equals(progressFailed));
      expect(
        runningMigrated?.exception?.description,
        equals('Task failed due to storage upgrade'),
      );

      final pausedMigrated = await storage.retrieveTaskRecord('legacy-paused');
      expect(pausedMigrated?.status, equals(TaskStatus.failed));
      expect(pausedMigrated?.progress, equals(progressFailed));

      final doneMigrated = await storage.retrieveTaskRecord('legacy-done');
      expect(doneMigrated?.status, equals(TaskStatus.complete));
      expect(doneMigrated?.progress, equals(1.0));
    });

    test(
      'P3: CRUD auto-initializes without deadlocking during migration',
      () async {
        await LocalStorePersistentStorage.testInitializeExecutor();
        await LocalStorePersistentStorage.testStoreTaskRecord(
          TaskRecord(
            DownloadTask(taskId: 'auto-init-1', url: 'https://example.com/a'),
            TaskStatus.enqueued,
            0.0,
            100,
          ),
        );
        fakeMigrated = false;
        final storage = NativePersistentStorage();
        // Do not call initialize() explicitly; retrieveTaskRecord triggers it.
        final rec = await storage.retrieveTaskRecord('auto-init-1');
        expect(fakeMigrated, isTrue);
        expect(rec?.status, equals(TaskStatus.failed));
      },
    );
  });
}
