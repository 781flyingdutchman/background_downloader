// ignore_for_file: avoid_print, empty_catches

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/base_downloader.dart';
import 'package:background_downloader/src/chunk.dart';
import 'package:background_downloader/src/desktop/parallel_download_isolate.dart';
import 'package:background_downloader/src/temp_file_cleanup.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const urlWithContentLength =
    'https://storage.googleapis'
    '.com/approachcharts/test/5MB-test.ZIP';
const urlWithContentLengthFileSize = 6207471;

void main() {
  test('createChunks', () {
    // one url, one chunk
    var task = ParallelDownloadTask(url: urlWithContentLength);
    expect(
      () => createChunks(task, {}),
      throwsA(const TypeMatcher<StateError>()),
    );
    expect(
      () => createChunks(task, {'content-length': '100'}),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('Server does not accept ranges'),
        ),
      ),
    );
    expect(
      () => createChunks(task, {'accept-ranges': 'bytes'}),
      throwsA(const TypeMatcher<StateError>()),
    );
    expect(
      () => createChunks(task, {
        'content-length': '-1',
        'accept-ranges': 'bytes',
      }),
      throwsA(const TypeMatcher<StateError>()),
    );
    var chunks = createChunks(task, {
      'content-length': '100',
      'accept-ranges': 'bytes',
    });
    expect(chunks.length, equals(1));
    var chunk = chunks.first;
    expect(chunk.url, equals(task.url));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(0));
    expect(chunk.toByte, equals(99));
    // one url, three chunks
    task = ParallelDownloadTask(url: urlWithContentLength, chunks: 3);
    chunks = createChunks(task, {
      'content-length': '100',
      'accept-ranges': 'bytes',
    });
    expect(chunks.length, equals(3));
    chunk = chunks.first;
    expect(chunk.url, equals(task.url));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(0));
    expect(chunk.toByte, equals(33));
    expect(chunk.parentTaskId, equals(task.taskId));
    expect(
      chunk.task.metaData,
      equals('{"parentTaskId":"${task.taskId}","from":0,"to":33}'),
    );
    expect(chunk.task.group, equals(BaseDownloader.chunkGroup));
    chunk = chunks[1];
    expect(chunk.url, equals(task.url));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(34));
    expect(chunk.toByte, equals(66));
    chunk = chunks[2];
    expect(chunk.url, equals(task.url));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(67));
    expect(chunk.toByte, equals(99));
    // two urls, two chunks
    task = ParallelDownloadTask(
      url: [urlWithContentLength, urlWithContentLength],
      chunks: 2,
    );
    chunks = createChunks(task, {
      'content-length': '100',
      'accept-ranges': 'bytes',
    });
    expect(chunks.length, equals(4));
    chunk = chunks.first;
    expect(chunk.url, equals(task.urls.first));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(0));
    expect(chunk.toByte, equals(24));
    chunk = chunks[1];
    expect(chunk.url, equals(task.urls.last));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(25));
    expect(chunk.toByte, equals(49));
    chunk = chunks[2];
    expect(chunk.url, equals(task.urls.first));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(50));
    expect(chunk.toByte, equals(74));
    chunk = chunks[3];
    expect(chunk.url, equals(task.urls.last));
    expect(
      chunk.filename.startsWith(backgroundDownloaderTempFilePrefix),
      isTrue,
    );
    expect(chunk.fromByte, equals(75));
    expect(chunk.toByte, equals(99));

    // C5 edge cases: high chunk counts relative to contentLength
    for (final (len, numChunks) in [(100, 11), (6, 4), (2, 5), (12, 4)]) {
      final edgeTask = ParallelDownloadTask(
        url: urlWithContentLength,
        chunks: numChunks,
      );
      final edgeChunks = createChunks(edgeTask, {
        'content-length': '$len',
        'accept-ranges': 'bytes',
      });
      expect(edgeChunks.length, equals(len < numChunks ? len : numChunks));
      var expectedFrom = 0;
      for (final c in edgeChunks) {
        expect(c.fromByte, equals(expectedFrom));
        expect(c.toByte, greaterThanOrEqualTo(c.fromByte));
        expect(c.toByte, lessThan(len));
        expectedFrom = c.toByte + 1;
      }
      expect(expectedFrom, equals(len));
    }

    expect(
      () => ParallelDownloadTask(url: urlWithContentLength, chunks: 0),
      throwsArgumentError,
    );
    expect(
      () => ParallelDownloadTask(url: urlWithContentLength, chunks: -2),
      throwsArgumentError,
    );
  });

  test('updates', () {
    final task = ParallelDownloadTask(url: urlWithContentLength, chunks: 3);
    parentTask = task;
    chunks = createChunks(task, {
      'content-length': urlWithContentLengthFileSize.toString(),
      'accept-ranges': 'bytes',
    });
    expect(chunks.length, equals(3));
    expect(chunks.first.toByte - chunks.first.fromByte, equals(2069156));
    // check progress update
    expect(parentTaskProgress(), equals(0.0));
    // fake 50% progress on first chunk (of 3)
    final progressUpdate = updateChunkProgress(
      TaskProgressUpdate(chunks.first.task, 0.5),
    );
    expect(progressUpdate, equals(0.5 / 3));
    // check status update towards complete
    expect(parentTaskStatus(), isNull);
    expect(
      updateChunkStatus(
        TaskStatusUpdate(chunks.first.task, TaskStatus.complete),
      ),
      isNull,
    );
    expect(
      updateChunkStatus(
        TaskStatusUpdate(chunks.last.task, TaskStatus.complete),
      ),
      isNull,
    );
    expect(
      updateChunkStatus(TaskStatusUpdate(chunks[1].task, TaskStatus.complete)),
      equals(TaskStatus.complete),
    );
    // check failed
    for (final chunk in chunks) {
      updateChunkStatus(TaskStatusUpdate(chunk.task, TaskStatus.failed));
    }
    expect(parentTaskStatus(), equals(TaskStatus.failed));
    // check notFound
    for (final chunk in chunks) {
      updateChunkStatus(TaskStatusUpdate(chunk.task, TaskStatus.notFound));
    }
    expect(parentTaskStatus(), equals(TaskStatus.notFound));
  });

  test('json chunks', () {
    final task = ParallelDownloadTask(url: urlWithContentLength, chunks: 3);
    chunks = createChunks(task, {
      'content-length': urlWithContentLengthFileSize.toString(),
      'accept-ranges': 'bytes',
    });
    final chunksJson = jsonEncode(chunks);
    final List<Chunk> decodedChunks = List.from(
      jsonDecode(chunksJson, reviver: Chunk.listReviver),
    );
    for (var i = 0; i < chunks.length; i++) {
      expect(chunks[i].parentTaskId, equals(decodedChunks[i].parentTaskId));
      expect(chunks[i].url, equals(decodedChunks[i].url));
      expect(chunks[i].filename, equals(decodedChunks[i].filename));
      expect(chunks[i].fromByte, equals(decodedChunks[i].fromByte));
      expect(chunks[i].toByte, equals(decodedChunks[i].toByte));
      expect(chunks[i].task, equals(decodedChunks[i].task));
      expect(chunks[i].task.metaData, equals(decodedChunks[i].task.metaData));
      expect(chunks[i].status, equals(decodedChunks[i].status));
      expect(chunks[i].progress, equals(decodedChunks[i].progress));
    }
  });

  test('H4: stitchChunks creates missing parent directories and cleans up on error', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final tempDir = await Directory.systemTemp.createTemp('bgd_h4_stitch_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (MethodCall call) async => tempDir.path,
        );
    try {
      final nestedDestDir = '${tempDir.path}/nested/output';
      final task = ParallelDownloadTask(
        url: urlWithContentLength,
        baseDirectory: BaseDirectory.root,
        directory: nestedDestDir,
        filename: 'stitched.bin',
        chunks: 2,
      );
      parentTask = task;
      chunks = createChunks(task, {
        'content-length': '10',
        'accept-ranges': 'bytes',
      });
      await File(await chunks[0].task.filePath()).writeAsBytes([1, 2, 3, 4, 5]);
      await File(await chunks[1].task.filePath())
          .writeAsBytes([6, 7, 8, 9, 10]);

      final result = await stitchChunks();
      expect(result, equals(TaskStatus.complete));
      final outFile = File(await task.filePath());
      expect(outFile.existsSync(), isTrue);
      expect(
        outFile.readAsBytesSync(),
        equals([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]),
      );

      // Missing second chunk fails and deletes partial outFile
      await File(await chunks[0].task.filePath()).writeAsBytes([1, 2, 3]);
      final failResult = await stitchChunks();
      expect(failResult, equals(TaskStatus.failed));
      expect(outFile.existsSync(), isFalse);
    } finally {
      await tempDir.delete(recursive: true);
    }
  });

  test(
    'H4: repeated cancel/pause/status updates do not double-complete completer',
    () {
      final task = ParallelDownloadTask(url: urlWithContentLength, chunks: 2);
      parentTask = task;
      lastTaskStatus = TaskStatus.running;
      parallelTaskStatusUpdateCompleter = Completer<TaskStatusUpdate>();
      chunks = createChunks(task, {
        'content-length': '100',
        'accept-ranges': 'bytes',
      });
      final rp = ReceivePort();
      cancelParallelDownloadTask(task, rp.sendPort);
      cancelParallelDownloadTask(task, rp.sendPort);
      pauseParallelDownloadTask(task, rp.sendPort);
      rp.close();
      expect(parallelTaskStatusUpdateCompleter.isCompleted, isTrue);
    },
  );
}
