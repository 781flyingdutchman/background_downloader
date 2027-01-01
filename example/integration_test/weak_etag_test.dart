import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// `Config.allowWeakETag`: resume after pause, against a server that behaves
/// like Express: weak ETags, yet byte ranges are supported.
///
/// The server runs inside the test, so no external test server is needed.
/// Skipped on iOS, where the system manages resume.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const chunkSize = 64 * 1024;
  final content = Uint8List.fromList(
    List.generate(4 * 1024 * 1024, (i) => (i * 31 + i ~/ 251) % 256),
  );

  late HttpServer server;
  late String eTag;
  late List<String?> requestedRanges;

  Future<void> serve(HttpRequest request) async {
    final range = request.headers.value(HttpHeaders.rangeHeader);
    requestedRanges.add(range);
    final start = range == null
        ? 0
        : int.parse(RegExp(r'^bytes=(\d+)-').firstMatch(range)!.group(1)!);
    final response = request.response
      ..bufferOutput = false
      ..statusCode = range == null ? HttpStatus.ok : HttpStatus.partialContent
      ..contentLength = content.length - start;
    response.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.etagHeader, eTag);
    if (range != null) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${content.length - 1}/${content.length}',
      );
    }
    try {
      for (var i = start; i < content.length; i += chunkSize) {
        final end = (i + chunkSize).clamp(0, content.length);
        response.add(Uint8List.sublistView(content, i, end));
        await response.flush();
        // slow enough to pause partway
        await Future.delayed(const Duration(milliseconds: 50));
      }
      await response.close();
    } catch (_) {
      // the client closed the connection, as it does on pause
    }
  }

  setUp(() async {
    requestedRanges = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(serve);
    await FileDownloader().reset();
  });

  tearDown(() async {
    FileDownloader().unregisterCallbacks();
    // persists across app restarts on Android
    await FileDownloader().configure(
      globalConfig: (Config.allowWeakETag, false),
    );
    await server.close(force: true);
  });

  Future<void> allowWeakETag(bool allow) async => expect(
    await FileDownloader().configure(
      globalConfig: (Config.allowWeakETag, allow),
    ),
    equals([(Config.allowWeakETag, '')]),
  );

  /// Downloads until some progress is made, pauses, sets the server's ETag to
  /// [eTagOnResume], resumes, and returns the task with its final update
  Future<(DownloadTask, TaskStatusUpdate)> pauseAndResume({
    required String eTagOnResume,
  }) async {
    final progressed = Completer<void>();
    final paused = Completer<void>();
    final finished = Completer<TaskStatusUpdate>();
    FileDownloader().registerCallbacks(
      taskStatusCallback: (update) {
        if (update.status == TaskStatus.paused && !paused.isCompleted) {
          paused.complete();
        }
        if (update.status.isFinalState && !finished.isCompleted) {
          finished.complete(update);
        }
      },
      taskProgressCallback: (update) {
        if (update.progress > 0.2 && !progressed.isCompleted) {
          progressed.complete();
        }
      },
    );
    final task = DownloadTask(
      url: 'http://127.0.0.1:${server.port}/file',
      filename: 'weak_etag_test.bin',
      updates: Updates.statusAndProgress,
      allowPause: true,
    );
    final file = File(await task.filePath());
    if (file.existsSync()) file.deleteSync();

    expect(await FileDownloader().enqueue(task), isTrue);
    await progressed.future;
    expect(await FileDownloader().pause(task), isTrue);
    await paused.future;
    eTag = eTagOnResume;
    expect(await FileDownloader().resume(task), isTrue);
    return (task, await finished.future);
  }

  Future<void> expectResumed(DownloadTask task, TaskStatusUpdate result) async {
    expect(result.exception?.description, isNull);
    expect(result.status, equals(TaskStatus.complete));
    // one request from the start, one from where it was paused
    expect(requestedRanges, hasLength(2));
    expect(requestedRanges.first, isNull);
    expect(requestedRanges.last, matches(r'^bytes=[1-9]\d*-$'));
    final file = File(await task.filePath());
    expect(await file.readAsBytes(), equals(content));
    file.deleteSync();
  }

  void expectRefused(TaskStatusUpdate result) {
    expect(result.status, equals(TaskStatus.failed));
    expect(result.exception?.description, startsWith('Cannot resume: ETag'));
    // it did ask for the rest, and refused it because of the ETag
    expect(requestedRanges, hasLength(2));
    expect(requestedRanges.last, matches(r'^bytes=[1-9]\d*-$'));
  }

  testWidgets(
    'off: resumes when a strong ETag is unchanged',
    timeout: const Timeout(Duration(minutes: 1)),
    skip: Platform.isIOS,
    (_) async {
      await allowWeakETag(false);
      eTag = '"400000-1a15904b57f"';
      final (task, result) = await pauseAndResume(eTagOnResume: eTag);
      await expectResumed(task, result);
    },
  );

  testWidgets(
    'off: does not resume when a weak ETag is unchanged',
    timeout: const Timeout(Duration(minutes: 1)),
    skip: Platform.isIOS,
    (_) async {
      await allowWeakETag(false);
      eTag = 'W/"400000-1a15904b57f"';
      final (_, result) = await pauseAndResume(eTagOnResume: eTag);
      expectRefused(result);
    },
  );

  testWidgets(
    'on: resumes when a weak ETag is unchanged',
    timeout: const Timeout(Duration(minutes: 1)),
    skip: Platform.isIOS,
    (_) async {
      await allowWeakETag(true);
      eTag = 'W/"400000-1a15904b57f"';
      final (task, result) = await pauseAndResume(eTagOnResume: eTag);
      await expectResumed(task, result);
    },
  );

  testWidgets(
    'on: does not resume when a weak ETag has changed',
    timeout: const Timeout(Duration(minutes: 1)),
    skip: Platform.isIOS,
    (_) async {
      await allowWeakETag(true);
      eTag = 'W/"400000-1a15904b57f"';
      final (_, result) = await pauseAndResume(
        eTagOnResume: 'W/"400000-1a15904ffff"',
      );
      expectRefused(result);
    },
  );
}
