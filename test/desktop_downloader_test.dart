import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// In-memory storage that avoids spawning LocalStore background isolates in
/// `flutter_tester` and throws when retrieving resume data for [failingTaskId].
class ThrowingStorage implements PersistentStorage {
  static const failingTaskId = 'storage_failure';

  final Map<String, TaskRecord> _records = {};
  final Map<String, Task> _paused = {};
  final Map<String, ResumeData> _resume = {};

  @override
  (String, int) get currentDatabaseVersion => ('Test', 1);

  @override
  Future<(String, int)> get storedDatabaseVersion async => ('Test', 1);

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
  Future<ResumeData?> retrieveResumeData(String taskId) async {
    if (taskId == failingTaskId) {
      throw StateError('Storage failure');
    }
    return _resume[taskId];
  }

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

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _h3BeforeTaskStart(Task task) async =>
    TaskStatusUpdate(
      task.copyWith(metaData: 'intercepted'),
      TaskStatus.complete,
      null,
      'cached-body',
      const {'x-test': '1'},
      200,
      'text/plain',
      'utf-8',
    );

@pragma('vm:entry-point')
Future<void> _h3OnTaskFinished(TaskStatusUpdate statusUpdate) async {
  await Future.delayed(const Duration(milliseconds: 100));
  final markerPath = statusUpdate.task.metaData;
  if (markerPath.isNotEmpty) {
    await File(markerPath)
        .writeAsString('finished:${statusUpdate.status.name}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    FileDownloader(persistentStorage: ThrowingStorage());
    debugDefaultTargetPlatformOverride = null;
  });

  test(
    'desktop task that throws before running fails, and frees its slot',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (1, null, null)),
        );
        final failingTask = DownloadTask(
          taskId: ThrowingStorage.failingTaskId,
          url: 'https://example.com/file.bin',
        );
        final result = await FileDownloader()
            .download(failingTask)
            .timeout(const Duration(seconds: 5));
        expect(result.status, equals(TaskStatus.failed));
        expect(result.exception?.description, contains('Storage failure'));
        // with maxConcurrent 1, a next task can only reach a final state if
        // the failing task released its slot
        final nextTask = DownloadTask(url: 'https://example.com/file2.bin');
        final nextResult = await FileDownloader()
            .download(nextTask)
            .timeout(const Duration(seconds: 5));
        expect(nextResult.status.isFinalState, isTrue);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test('C12: MultiUploadTask with duplicate file path writes both parts before closing boundary', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final tempDir = await Directory.systemTemp.createTemp('bgd_c12_');
    final testFile = File('${tempDir.path}/dup.txt')
      ..writeAsStringSync('hello-dup');
    late String capturedBody;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      capturedBody = await utf8.decodeStream(request);
      request.response.statusCode = 200;
      await request.response.close();
    });
    try {
      await FileDownloader().configure(
        globalConfig: (Config.holdingQueue, (10, null, null)),
      );
      final task = MultiUploadTask(
        url: 'http://127.0.0.1:${server.port}/upload',
        files: [('first', testFile.path), ('second', testFile.path)],
      );
      final result = await FileDownloader()
          .upload(task)
          .timeout(const Duration(seconds: 5));
      expect(result.status, equals(TaskStatus.complete));
      expect(capturedBody, contains('name="first"'));
      expect(capturedBody, contains('name="second"'));
      expect(RegExp('--\r\n\$').allMatches(capturedBody).length, equals(1));
      final firstIdx = capturedBody.indexOf('name="first"');
      final secondIdx = capturedBody.indexOf('name="second"');
      final termIdx = capturedBody.lastIndexOf('--\r\n');
      expect(firstIdx, lessThan(secondIdx));
      expect(secondIdx, lessThan(termIdx));
    } finally {
      await serverSub.cancel();
      await server.close(force: true);
      await tempDir.delete(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('H1: upload times out with TaskConnectionException when server stalls after body', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final tempDir = await Directory.systemTemp.createTemp('bgd_h1_');
    File('${tempDir.path}/h1.bin').writeAsBytesSync(List<int>.filled(1024, 65));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      await request.drain<void>();
      await Future.delayed(const Duration(milliseconds: 1200));
      try {
        request.response.statusCode = 200;
        await request.response.close();
      } catch (_) {}
    });
    try {
      await FileDownloader().configure(
        desktopConfig: (
          Config.requestTimeout,
          const Duration(milliseconds: 300),
        ),
      );
      final task = UploadTask(
        url: 'http://127.0.0.1:${server.port}/upload',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'h1.bin',
        post: 'binary',
      );
      final result = await FileDownloader()
          .upload(task)
          .timeout(const Duration(seconds: 5));
      expect(result.status, equals(TaskStatus.failed));
      expect(result.exception, isA<TaskConnectionException>());
    } finally {
      await FileDownloader().configure(
        desktopConfig: (Config.requestTimeout, const Duration(seconds: 60)),
      );
      await serverSub.cancel();
      await server.close(force: true);
      await tempDir.delete(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('H2: binary and multipart uploads returning immediate 200 OK report complete without exception', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final tempDir = await Directory.systemTemp.createTemp('bgd_h2_');
    File('${tempDir.path}/h2.bin').writeAsBytesSync(List<int>.filled(64, 7));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      await request.drain<void>();
      request.response.statusCode = 200;
      request.response.write('ok');
      await request.response.close();
    });
    try {
      final binaryTask = UploadTask(
        url: 'http://127.0.0.1:${server.port}/bin',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'h2.bin',
        post: 'binary',
      );
      final binaryRes = await FileDownloader()
          .upload(binaryTask)
          .timeout(const Duration(seconds: 5));
      expect(binaryRes.status, equals(TaskStatus.complete));
      expect(binaryRes.exception, isNull);
      expect(binaryRes.responseStatusCode, equals(200));
      expect(binaryRes.responseBody, equals('ok'));

      final multipartTask = UploadTask(
        url: 'http://127.0.0.1:${server.port}/multi',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'h2.bin',
      );
      final multiRes = await FileDownloader()
          .upload(multipartTask)
          .timeout(const Duration(seconds: 5));
      expect(multiRes.status, equals(TaskStatus.complete));
      expect(multiRes.exception, isNull);
      expect(multiRes.responseStatusCode, equals(200));
      expect(multiRes.responseBody, equals('ok'));
    } finally {
      await serverSub.cancel();
      await server.close(force: true);
      await tempDir.delete(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('H3: beforeTaskStart frees holding queue slot and preserves mimeType/charSet, and async onTaskFinished is awaited', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final tempDir = await Directory.systemTemp.createTemp('bgd_h3_');
    final markerFile = File('${tempDir.path}/finished_marker.txt');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      request.response.statusCode = 200;
      request.response.write('done');
      await request.response.close();
    });
    try {
      await FileDownloader().configure(
        globalConfig: (Config.holdingQueue, (1, null, null)),
      );
      final interceptedTask = DownloadTask(
        url: 'http://127.0.0.1:${server.port}/never-hit',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'intercepted.txt',
        options: TaskOptions(beforeTaskStart: _h3BeforeTaskStart),
      );
      final interceptedResult = await FileDownloader()
          .download(interceptedTask)
          .timeout(const Duration(seconds: 5));
      expect(interceptedResult.status, equals(TaskStatus.complete));
      expect(interceptedResult.task.metaData, equals('intercepted'));
      expect(interceptedResult.responseBody, equals('cached-body'));
      expect(interceptedResult.mimeType, equals('text/plain'));
      expect(interceptedResult.charSet, equals('utf-8'));

      final nextTask = DataTask(
        url: 'http://127.0.0.1:${server.port}/ok',
        metaData: markerFile.path,
        options: TaskOptions(onTaskFinished: _h3OnTaskFinished),
      );
      final nextResult = await FileDownloader()
          .transmit(nextTask)
          .timeout(const Duration(seconds: 5));
      expect(nextResult.status, equals(TaskStatus.complete));
      await Future.delayed(const Duration(milliseconds: 250));
      expect(markerFile.existsSync(), isTrue);
      expect(markerFile.readAsStringSync(), equals('finished:complete'));
    } finally {
      await FileDownloader().configure(
        globalConfig: (Config.holdingQueue, (10, null, null)),
      );
      await serverSub.cancel();
      await server.close(force: true);
      await tempDir.delete(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('H4: canceling multipartUpload returns canceled immediately without waiting for requestTimeout', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final tempDir = await Directory.systemTemp.createTemp('bgd_h4_cancel_');
    File('${tempDir.path}/h4.bin').writeAsBytesSync(List<int>.filled(64, 9));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final holdCompleter = Completer<void>();
    final serverSub = server.listen((request) async {
      // Hold connection open without responding until test cleanup
      await holdCompleter.future;
      try {
        await request.response.close();
      } catch (_) {}
    });
    try {
      final task = UploadTask(
        url: 'http://127.0.0.1:${server.port}/slow-multi',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'h4.bin',
      );
      final future = FileDownloader().upload(task);
      await Future.delayed(const Duration(milliseconds: 100));
      await FileDownloader().cancelTaskWithId(task.taskId);
      final result = await future.timeout(const Duration(seconds: 3));
      expect(result.status, equals(TaskStatus.canceled));
    } finally {
      if (!holdCompleter.isCompleted) holdCompleter.complete();
      await serverSub.cancel();
      await server.close(force: true);
      await tempDir.delete(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test(
    'mTLS invalid certificate bytes fail download cleanly instead of hanging',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final tempDir = await Directory.systemTemp.createTemp('bgd_mtls_fail_');
      try {
        const localConfig = MTLSConfig(
          host: '127.0.0.1',
          certificateBytes: [1, 2, 3],
          privateKeyBytes: [4, 5, 6],
        );
        await FileDownloader().configure(
          desktopConfig: [
            (Config.tempFilePath, tempDir.path),
            (Config.mTLS, localConfig),
          ],
        );
        final task = DownloadTask(
          url: 'http://127.0.0.1:1/file.bin',
          directory: tempDir.path,
          baseDirectory: BaseDirectory.root,
          filename: 'file.bin',
        );
        final result = await FileDownloader()
            .download(task)
            .timeout(const Duration(seconds: 5));
        expect(result.status, equals(TaskStatus.failed));
        expect(result.exception?.description, contains('Certificate'));
      } finally {
        await FileDownloader().configure(
          desktopConfig: [(Config.tempFilePath, false), (Config.mTLS, false)],
        );
        await tempDir.delete(recursive: true);
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test('binary UploadTask retry preserves Range header on retries without forwarding it to server', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final tempDir = await Directory.systemTemp.createTemp('bgd_range_retry_');
    final payload = List<int>.generate(30, (i) => i);
    File('${tempDir.path}/range_retry.bin').writeAsBytesSync(payload);
    final receivedRangeHeaders = <String?>[];
    final receivedBodies = <List<int>>[];
    var attempts = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final serverSub = server.listen((request) async {
      attempts += 1;
      receivedRangeHeaders.add(request.headers.value('range'));
      final body = await request.fold<List<int>>(
        <int>[],
        (buf, chunk) => buf..addAll(chunk),
      );
      receivedBodies.add(body);
      request.response.statusCode = attempts == 1 ? 500 : 200;
      await request.response.close();
    });
    try {
      final task = UploadTask(
        url: 'http://127.0.0.1:${server.port}/range-retry',
        directory: tempDir.path,
        baseDirectory: BaseDirectory.root,
        filename: 'range_retry.bin',
        post: 'binary',
        httpRequestMethod: 'PUT',
        headers: {'Range': 'bytes=10-19'},
        retries: 1,
      );
      final result = await FileDownloader()
          .upload(task)
          .timeout(const Duration(seconds: 10));
      expect(result.status, equals(TaskStatus.complete));
      expect(attempts, equals(2));
      expect(receivedRangeHeaders, equals([null, null]));
      final expectedSlice = List<int>.generate(10, (i) => i + 10);
      expect(receivedBodies[0], equals(expectedSlice));
      expect(receivedBodies[1], equals(expectedSlice));
    } finally {
      await serverSub.cancel();
      await server.close(force: true);
      await tempDir.delete(recursive: true);
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
