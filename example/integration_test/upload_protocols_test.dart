// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/gcs.dart';
import 'package:background_downloader/s3.dart';
import 'package:background_downloader/tus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'test_utils.dart';

@pragma('vm:entry-point')
Future<Task?> _s3ResignOnTaskStart(Task task) async {
  final meta = S3SubTaskMeta.tryParse(task.metaData);
  if (meta != null && meta.phase == S3SubTaskPhase.uploadPart) {
    final uri = Uri.parse(task.url);
    final sigValue = meta.attempt == 1
        ? 'expired'
        : 'fresh_retry_${meta.attempt}';
    final updated = uri.replace(
      queryParameters: {...uri.queryParameters, 'sig': sigValue},
    );
    return task.copyWith(url: updated.toString());
  }
  return task;
}

const _nativeRetryProtocol = 'native_retry_regression';

@pragma('vm:entry-point')
LogicalTaskHandler _nativeRetryRegressionFactory() =>
    _NativeRetryRegressionHandler();

@pragma('vm:entry-point')
Future<Task?> _nativeRetryOnTaskStart(Task task) async {
  final uri = Uri.parse(task.url);
  final sigValue = task.retriesRemaining == task.retries ? 'expired' : 'fresh';
  final updated = uri.replace(
    queryParameters: {...uri.queryParameters, 'sig': sigValue},
  );
  return task.copyWith(url: updated.toString());
}

final class _NativeRetryRegressionHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final subTask = UploadTask(
      taskId: '${context.task.taskId}_part1',
      url: context.task.url,
      filename: context.task.filename,
      directory: context.task.directory,
      baseDirectory: context.task.baseDirectory,
      post: 'binary',
      httpRequestMethod: 'PUT',
      headers: {'Range': 'bytes=1024-5119'},
      retries: 2,
      updates: Updates.status,
      options: context.task.options,
    );
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(subTask, progressWeight: 1.0)],
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async => switch (update.status) {
    .complete => LogicalTaskResponse.complete(
      context.task,
      responseHeaders: update.responseHeaders,
      responseStatusCode: update.responseStatusCode,
    ),
    .failed || .notFound || .canceled => LogicalTaskResponse.fail(
      context.task,
      update.exception ?? TaskException('Sub-task ended with ${update.status}'),
    ),
    .paused ||
    .enqueued ||
    .running ||
    .waitingToRetry => const LogicalTaskResponse(),
  };
}

void main() {
  late StreamSubscription<TaskUpdate> updatesSubscription;
  late StreamController<TaskUpdate> broadcastUpdates;
  final statusEvents = <TaskStatusUpdate>[];
  final progressEvents = <TaskProgressUpdate>[];
  final createdFiles = <String>[];

  Future<String> createTestUploadFile(String filename, List<int> bytes) async {
    final docsDir = await getApplicationDocumentsDirectory();
    final path = p.join(docsDir.path, filename);
    await File(path).writeAsBytes(bytes, flush: true);
    createdFiles.add(path);
    return path;
  }

  Future<void> deleteTrackedArtifacts() async {
    for (final filePath in createdFiles) {
      final file = File(filePath);
      if (await file.exists()) {
        await file.delete();
      }
    }
    createdFiles.clear();
  }

  Future<TaskStatusUpdate> waitForFinalStatus(
    String taskId, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final existing = statusEvents.where(
      (e) => e.task.taskId == taskId && e.status.isFinalState,
    );
    if (existing.isNotEmpty) {
      return existing.last;
    }
    final completer = Completer<TaskStatusUpdate>();
    late StreamSubscription<TaskUpdate> sub;
    sub = broadcastUpdates.stream.listen((update) {
      if (update is TaskStatusUpdate &&
          update.task.taskId == taskId &&
          update.status.isFinalState &&
          !completer.isCompleted) {
        completer.complete(update);
      }
    });
    try {
      return await completer.future.timeout(timeout);
    } finally {
      await sub.cancel();
    }
  }

  Future<void> waitForStatus(
    String taskId,
    TaskStatus target, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (statusEvents.any(
      (e) => e.task.taskId == taskId && e.status == target,
    )) {
      return;
    }
    final completer = Completer<void>();
    late StreamSubscription<TaskUpdate> sub;
    sub = broadcastUpdates.stream.listen((update) {
      if (update is TaskStatusUpdate &&
          update.task.taskId == taskId &&
          update.status == target &&
          !completer.isCompleted) {
        completer.complete();
      }
    });
    try {
      await completer.future.timeout(timeout);
    } finally {
      await sub.cancel();
    }
  }

  Future<void> waitForProgressAbove(
    String taskId,
    double threshold, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (progressEvents.any(
      (e) =>
          e.task.taskId == taskId && e.progress > threshold && e.progress < 1.0,
    )) {
      return;
    }
    final completer = Completer<void>();
    late StreamSubscription<TaskUpdate> sub;
    sub = broadcastUpdates.stream.listen((update) {
      if (update is TaskProgressUpdate &&
          update.task.taskId == taskId &&
          update.progress > threshold &&
          update.progress < 1.0 &&
          !completer.isCompleted) {
        completer.complete();
      }
    });
    try {
      await completer.future.timeout(timeout);
    } finally {
      await sub.cancel();
    }
  }

  setUp(() async {
    await defaultSetup();
    statusEvents.clear();
    progressEvents.clear();
    broadcastUpdates = StreamController<TaskUpdate>.broadcast();
    updatesSubscription = FileDownloader().updates.listen((update) {
      switch (update) {
        case TaskStatusUpdate():
          statusEvents.add(update);
        case TaskProgressUpdate():
          progressEvents.add(update);
      }
      broadcastUpdates.add(update);
    });
    await registerTusLogicalTaskHandler();
    await registerS3LogicalTaskHandler();
    await registerGcsLogicalTaskHandler();
    await FileDownloader().registerLogicalTaskHandler(
      protocol: _nativeRetryProtocol,
      factory: _nativeRetryRegressionFactory,
    );
    await http.post(Uri.parse('http://$localServerHostPort/tus/reset'));
    await http.post(Uri.parse('http://$localServerHostPort/s3/reset'));
    await http.post(Uri.parse('http://$localServerHostPort/gcs/reset'));
  });

  tearDown(() async {
    await updatesSubscription.cancel();
    await broadcastUpdates.close();
    await FileDownloader().unregisterLogicalTaskHandler(tusProtocol);
    await FileDownloader().unregisterLogicalTaskHandler(s3Protocol);
    await FileDownloader().unregisterLogicalTaskHandler(gcsProtocol);
    await FileDownloader().unregisterLogicalTaskHandler(_nativeRetryProtocol);
    await deleteTrackedArtifacts();
    await defaultTearDown();
  });

  group('TUS Upload Protocol', () {
    testWidgets(
      'multi-chunk POST + PATCH upload with mid-chunk partial failure HEAD recovery',
      (tester) async {
        final payload = List<int>.generate(30 * 1024, (i) => (i * 19) & 0xff);
        await createTestUploadFile('tus_test.bin', payload);

        final task = TusUploadTask.create(
          url:
              'http://$localServerHostPort/tus/files?fail_once=tus_p1&partial_fail=true',
          filename: 'tus_test.bin',
          chunkSize: 8 * 1024,
          uploadMetadata: {'filename': 'tus_test.bin'},
          subTaskRetries: 2,
        );
        expect(await FileDownloader().enqueue(task), isTrue);

        final finalUpdate = await waitForFinalStatus(task.taskId);
        expect(finalUpdate.status, TaskStatus.complete);

        final location = finalUpdate.responseHeaders?['location'];
        expect(location, isNotNull);
        final resourcePath = Uri.parse(location!).path;
        final dataResp = await http.get(
          Uri.parse('http://$localServerHostPort$resourcePath/data'),
        );
        expect(dataResp.statusCode, 200);
        expect(dataResp.bodyBytes, equals(payload));
        expect(
          dataResp.headers['x-tus-metadata'],
          'filename ${base64Encode(utf8.encode('tus_test.bin'))}',
        );
      },
    );

    testWidgets('pause and resume recovers offset via HEAD', (tester) async {
      final payload = List<int>.generate(32 * 1024, (i) => (i + 11) & 0xff);
      await createTestUploadFile('tus_pause.bin', payload);

      final task = TusUploadTask.create(
        url: 'http://$localServerHostPort/tus/files?delay=0.35',
        filename: 'tus_pause.bin',
        chunkSize: 8 * 1024,
        allowPause: true,
      );
      expect(await FileDownloader().enqueue(task), isTrue);

      await waitForProgressAbove(task.taskId, 0.05);
      expect(await FileDownloader().pause(task), isTrue);
      await waitForStatus(task.taskId, TaskStatus.paused);

      expect(await FileDownloader().resume(task), isTrue);
      final finalUpdate = await waitForFinalStatus(task.taskId);
      expect(finalUpdate.status, TaskStatus.complete);

      final resourcePath = Uri.parse(finalUpdate.responseHeaders!['location']!)
          .path;
      final dataResp = await http.get(
        Uri.parse('http://$localServerHostPort$resourcePath/data'),
      );
      expect(dataResp.statusCode, 200);
      expect(dataResp.bodyBytes, equals(payload));
    });

    testWidgets('Auth token refresh forwards to TUS sub-tasks', (tester) async {
      final payload = List<int>.generate(16 * 1024, (i) => (i * 7) & 0xff);
      await createTestUploadFile('tus_auth.bin', payload);

      final auth = Auth(
        accessToken: 'expired_token',
        accessTokenExpiryTime: DateTime.now().subtract(
          const Duration(minutes: 5),
        ),
        accessHeaders: {'Authorization': 'Bearer {accessToken}'},
        refreshToken: 'refresh_1',
        refreshUrl: refreshTestUrl,
        onAuth: defaultOnAuth,
      );

      final task = TusUploadTask.create(
        url:
            'http://$localServerHostPort/tus/files?require_token=new_access_token',
        filename: 'tus_auth.bin',
        chunkSize: 8 * 1024,
        options: TaskOptions(auth: auth),
      );
      expect(await FileDownloader().enqueue(task), isTrue);

      final finalUpdate = await waitForFinalStatus(task.taskId);
      expect(finalUpdate.status, TaskStatus.complete);

      final resourcePath = Uri.parse(finalUpdate.responseHeaders!['location']!)
          .path;
      final dataResp = await http.get(
        Uri.parse('http://$localServerHostPort$resourcePath/data'),
      );
      expect(dataResp.statusCode, 200);
      expect(dataResp.bodyBytes, equals(payload));
    });
  });

  group('S3 Multipart Upload Protocol', () {
    testWidgets('concurrent 3-phase multipart upload respects maxConcurrentParts', (
      tester,
    ) async {
      final payload = List<int>.generate(40 * 1024, (i) => (i * 23) & 0xff);
      await createTestUploadFile('s3_concurrent.bin', payload);

      final task = S3MultipartUploadTask.create(
        url:
            'http://$localServerHostPort/s3/object/folder/s3_concurrent.bin?delay=0.15',
        filename: 's3_concurrent.bin',
        partSize: 8 * 1024,
        maxConcurrentParts: 2,
      );
      expect(await FileDownloader().enqueue(task), isTrue);

      final finalUpdate = await waitForFinalStatus(task.taskId);
      expect(finalUpdate.status, TaskStatus.complete);

      final dataResp = await http.get(
        Uri.parse(
          'http://$localServerHostPort/s3/object/folder/s3_concurrent.bin/data',
        ),
      );
      expect(dataResp.statusCode, 200);
      expect(dataResp.bodyBytes, equals(payload));

      final statsResp = await http.get(
        Uri.parse('http://$localServerHostPort/s3/stats'),
      );
      final stats = jsonDecode(statsResp.body) as Map<String, dynamic>;
      expect(stats['maxConcurrent'] as int, lessThanOrEqualTo(2));
      expect(stats['maxConcurrent'] as int, greaterThanOrEqualTo(1));
    });

    testWidgets(
      'expired pre-signed URL (403) is re-signed via TaskOptions.onTaskStart on retry',
      (tester) async {
        final payload = List<int>.generate(16 * 1024, (i) => (i * 13) & 0xff);
        await createTestUploadFile('s3_resign.bin', payload);

        final task = S3MultipartUploadTask.create(
          url: 'http://$localServerHostPort/s3/object/folder/s3_resign.bin',
          filename: 's3_resign.bin',
          partSize: 8 * 1024,
          subTaskRetries: 2,
          options: TaskOptions(onTaskStart: _s3ResignOnTaskStart),
        );
        expect(await FileDownloader().enqueue(task), isTrue);

        final finalUpdate = await waitForFinalStatus(
          task.taskId,
          timeout: const Duration(seconds: 90),
        );
        expect(finalUpdate.status, TaskStatus.complete);

        final dataResp = await http.get(
          Uri.parse(
            'http://$localServerHostPort/s3/object/folder/s3_resign.bin/data',
          ),
        );
        expect(dataResp.statusCode, 200);
        expect(dataResp.bodyBytes, equals(payload));
      },
    );

    testWidgets('pause and resume preserves completed parts', (tester) async {
      final payload = List<int>.generate(32 * 1024, (i) => (i + 7) & 0xff);
      await createTestUploadFile('s3_pause.bin', payload);

      final task = S3MultipartUploadTask.create(
        url:
            'http://$localServerHostPort/s3/object/folder/s3_pause.bin?delay=0.35',
        filename: 's3_pause.bin',
        partSize: 8 * 1024,
        maxConcurrentParts: 1,
        allowPause: true,
      );
      expect(await FileDownloader().enqueue(task), isTrue);

      await waitForProgressAbove(task.taskId, 0.05);
      expect(await FileDownloader().pause(task), isTrue);
      await waitForStatus(task.taskId, TaskStatus.paused);

      expect(await FileDownloader().resume(task), isTrue);
      final finalUpdate = await waitForFinalStatus(task.taskId);
      expect(finalUpdate.status, TaskStatus.complete);

      final dataResp = await http.get(
        Uri.parse(
          'http://$localServerHostPort/s3/object/folder/s3_pause.bin/data',
        ),
      );
      expect(dataResp.statusCode, 200);
      expect(dataResp.bodyBytes, equals(payload));
    });
  });

  group('GCS Resumable Upload Protocol', () {
    testWidgets(
      'handles 308 Resume Incomplete + Range chunks and recovers from 503',
      (tester) async {
        final payload = List<int>.generate(30 * 1024, (i) => (i * 29) & 0xff);
        await createTestUploadFile('gcs_test.bin', payload);

        final task = GcsUploadTask.create(
          url:
              'http://$localServerHostPort/gcs/upload?uploadType=resumable&fail_once=gcs_1&commit_before_fail=true',
          filename: 'gcs_test.bin',
          chunkSize: 8 * 1024,
          objectMetadata: {'name': 'gcs_test.bin'},
          subTaskRetries: 2,
        );
        expect(await FileDownloader().enqueue(task), isTrue);

        final finalUpdate = await waitForFinalStatus(task.taskId);
        expect(finalUpdate.status, TaskStatus.complete);
        expect(finalUpdate.responseBody, isNotNull);
        final jsonResp =
            jsonDecode(finalUpdate.responseBody!) as Map<String, dynamic>;
        expect(jsonResp['size'], '${payload.length}');
        expect(jsonResp['metadata']?['name'], 'gcs_test.bin');

        final sessionPath = Uri.parse(finalUpdate.responseHeaders!['location']!)
            .path;
        final dataResp = await http.get(
          Uri.parse('http://$localServerHostPort$sessionPath/data'),
        );
        expect(dataResp.statusCode, 200);
        expect(dataResp.bodyBytes, equals(payload));
      },
    );

    testWidgets('pause and resume continues resumable GCS session', (
      tester,
    ) async {
      final payload = List<int>.generate(32 * 1024, (i) => (i + 3) & 0xff);
      await createTestUploadFile('gcs_pause.bin', payload);

      final task = GcsUploadTask.create(
        url:
            'http://$localServerHostPort/gcs/upload?uploadType=resumable&delay=0.35',
        filename: 'gcs_pause.bin',
        chunkSize: 8 * 1024,
        allowPause: true,
      );
      expect(await FileDownloader().enqueue(task), isTrue);

      await waitForProgressAbove(task.taskId, 0.05);
      expect(await FileDownloader().pause(task), isTrue);
      await waitForStatus(task.taskId, TaskStatus.paused);

      expect(await FileDownloader().resume(task), isTrue);
      final finalUpdate = await waitForFinalStatus(task.taskId);
      expect(finalUpdate.status, TaskStatus.complete);

      final sessionPath = Uri.parse(finalUpdate.responseHeaders!['location']!)
          .path;
      final dataResp = await http.get(
        Uri.parse('http://$localServerHostPort$sessionPath/data'),
      );
      expect(dataResp.statusCode, 200);
      expect(dataResp.bodyBytes, equals(payload));
    });
  });

  group('Native Sub-Task Retry Regressions', () {
    testWidgets(
      'native sub-task retry with onTaskStart preserves Range and clears modified task state',
      (tester) async {
        final payload = List<int>.generate(16 * 1024, (i) => (i * 31) & 0xff);
        await createTestUploadFile('native_retry_regression.bin', payload);

        final initResp = await http.post(
          Uri.parse(
            'http://$localServerHostPort/s3/object/folder/native_retry_regression.bin?uploads',
          ),
        );
        expect(initResp.statusCode, 200);
        final uploadIdMatch = RegExp(r'<UploadId>([^<]+)</UploadId>')
            .firstMatch(initResp.body);
        expect(uploadIdMatch, isNotNull);
        final uploadId = uploadIdMatch!.group(1)!;

        final task = LogicalTask(
          protocol: _nativeRetryProtocol,
          url:
              'http://$localServerHostPort/s3/object/folder/native_retry_regression.bin?partNumber=1&uploadId=$uploadId',
          filename: 'native_retry_regression.bin',
          options: TaskOptions(onTaskStart: _nativeRetryOnTaskStart),
        );
        expect(await FileDownloader().enqueue(task), isTrue);

        final finalUpdate = await waitForFinalStatus(
          task.taskId,
          timeout: const Duration(seconds: 60),
        );
        expect(finalUpdate.status, TaskStatus.complete);

        final eTag = finalUpdate.responseHeaders?['etag'];
        expect(eTag, isNotNull);

        final completeXml =
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<CompleteMultipartUpload>'
            '<Part><PartNumber>1</PartNumber><ETag>$eTag</ETag></Part>'
            '</CompleteMultipartUpload>';
        final completeResp = await http.post(
          Uri.parse(
            'http://$localServerHostPort/s3/object/folder/native_retry_regression.bin?uploadId=$uploadId',
          ),
          headers: {'Content-Type': 'application/xml'},
          body: completeXml,
        );
        expect(completeResp.statusCode, 200);

        final dataResp = await http.get(
          Uri.parse(
            'http://$localServerHostPort/s3/object/folder/native_retry_regression.bin/data',
          ),
        );
        expect(dataResp.statusCode, 200);
        expect(dataResp.bodyBytes, equals(payload.sublist(1024, 5120)));
      },
    );
  });
}
