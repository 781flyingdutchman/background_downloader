// ignore_for_file: avoid_print

import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'test_utils.dart';

void main() {
  setUp(() async {
    Logger.root.level = Level.ALL;
    Logger.root.onRecord.listen((LogRecord rec) {
      debugPrint(
        '${rec.loggerName}>${rec.level.name}: ${rec.time}: ${rec.message}',
      );
    });
    WidgetsFlutterBinding.ensureInitialized();
    await FileDownloader().ready;
    await FileDownloader().database.deleteAllRecords();
  });

  tearDown(() async {
    await FileDownloader().reset();
    await FileDownloader().database.deleteAllRecords();
    FileDownloader().destroy();
  });

  testWidgets('default storage backend matches platform', (tester) async {
    final storage = FileDownloader().database.storage;
    if (Platform.isAndroid || Platform.isIOS) {
      expect(storage, isA<NativePersistentStorage>());
      expect(await storage.storedDatabaseVersion, equals(('NativeSqlite', 1)));
    } else {
      expect(storage, isA<LocalStorePersistentStorage>());
    }
  });

  testWidgets(
    'CRUD, queries, deletions, updates stream, and cleanUp',
    timeout: const Timeout(Duration(minutes: 2)),
    (tester) async {
      final database = FileDownloader().database;
      final t1 = DownloadTask(
        url: urlWithContentLength,
        filename: 'native_db_1.bin',
        group: 'groupA',
      );
      final t2 = DownloadTask(
        url: urlWithContentLength,
        filename: 'native_db_2.bin',
        group: 'groupB',
      );
      final t3 = DownloadTask(
        url: urlWithContentLength,
        filename: 'native_db_3.bin',
        group: 'groupA',
        creationTime: DateTime.now().subtract(const Duration(days: 7)),
      );
      final r1 = TaskRecord(t1, TaskStatus.complete, 1.0, 100);
      final r2 = TaskRecord(t2, TaskStatus.running, 0.5, 200);
      final r3 = TaskRecord(t3, TaskStatus.failed, -1.0, -1);

      final streamedFuture = expectLater(
        database.updates,
        emitsInOrder([r1, r2, r3]),
      );

      await database.updateRecord(r1);
      await database.updateRecord(r2);
      await database.updateRecord(r3);
      await streamedFuture;

      expect(await database.recordForId(t1.taskId), equals(r1));
      expect(await database.recordForId('nonexistent_id'), isNull);
      expect((await database.allRecords()).length, equals(3));
      expect(await database.allRecords(group: 'groupB'), equals([r2]));
      expect(
        await database.allRecordsWithStatus(TaskStatus.failed, group: 'groupA'),
        equals([r3]),
      );

      // cleanUp removes records older than 3 days (t3)
      database.cleanUp(maxAge: const Duration(days: 3), maxRecordCount: 10);
      await Future.delayed(const Duration(seconds: 2));
      expect(await database.recordForId(t3.taskId), isNull);
      expect((await database.allRecords()).length, equals(2));

      await database.deleteAllRecords(group: 'groupB');
      expect(await database.allRecords(), equals([r1]));

      await database.deleteRecordWithId(t1.taskId);
      expect(await database.allRecords(), isEmpty);
    },
  );

  testWidgets(
    'trackTasks records real download lifecycle in native database',
    timeout: const Timeout(Duration(minutes: 2)),
    (tester) async {
      await defaultSetup();
      addTearDown(defaultTearDown);

      await FileDownloader().trackTasks();
      final downloadTask = DownloadTask(
        url: urlWithoutContentLength,
        filename: defaultFilename,
      );
      final result = await FileDownloader().download(downloadTask);
      expect(result.status, equals(TaskStatus.complete));

      final record = await FileDownloader().database.recordForId(
        downloadTask.taskId,
      );
      expect(record, isNotNull);
      expect(record?.status, equals(TaskStatus.complete));
      expect(record?.progress, equals(1.0));
    },
  );

  testWidgets(
    'migrates legacy LocalStore records into NativePersistentStorage once',
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !(Platform.isAndroid || Platform.isIOS),
    (tester) async {
      final storage =
          FileDownloader().database.storage as NativePersistentStorage;
      final supportDir = await getApplicationSupportDirectory();
      final legacyTask = DownloadTask(
        taskId: 'migrated_legacy_task_1',
        url: urlWithoutContentLength,
        filename: 'legacy.bin',
        group: 'legacyGroup',
      );
      final legacyRecord = TaskRecord(
        legacyTask,
        TaskStatus.complete,
        1.0,
        2048,
      );

      // Seed a legacy LocalStore record on disk
      final legacyStore = LocalStorePersistentStorage();
      await legacyStore.initialize();
      await legacyStore.storeTaskRecord(legacyRecord);
      await legacyStore.close();

      final legacyRecordsDir = Directory(
        path.join(supportDir.path, LocalStorePersistentStorage.taskRecordsPath),
      );
      expect(await legacyRecordsDir.exists(), isTrue);

      // Re-run migration and confirm the record moves to SQLite and old dir is removed
      await storage.resetMigrationFlagForTesting();
      await storage.initialize();

      expect(
        await FileDownloader().database.recordForId(legacyTask.taskId),
        equals(legacyRecord),
      );
      expect(await legacyRecordsDir.exists(), isFalse);
      const methodChannel = MethodChannel('com.bbflight.background_downloader');
      final versionInfo = await methodChannel.invokeMethod<List<dynamic>>(
        'taskRecordVersion',
      );
      expect(versionInfo?[2], isTrue);
    },
  );
}
