import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/s3.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:background_downloader/src/upload_protocols/upload_protocol_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final Map<String, int> _resignCounts = {};

@pragma('vm:entry-point')
Future<Task?> _resigningOnTaskStart(Task task) async {
  final meta = S3SubTaskMeta.tryParse(task.metaData);
  if (meta != null && meta.phase == S3SubTaskPhase.uploadPart) {
    final key = '${meta.uploadId}:${meta.partNumber}';
    _resignCounts[key] = meta.attempt;
    // First attempt receives an expired signature; retry receives a fresh one.
    final uri = Uri.parse(task.url);
    final updated = uri.replace(
      queryParameters: {
        ...uri.queryParameters,
        'sig': meta.attempt == 1 ? 'expired' : 'fresh_${meta.attempt}',
      },
    );
    return task.copyWith(url: updated.toString());
  }
  return task;
}

void main() {
  group('S3 helpers', () {
    test('parseS3UploadIdFromXml & buildS3CompleteMultipartXml', () {
      const xml = '''
<?xml version="1.0" encoding="UTF-8"?>
<InitiateMultipartUploadResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
  <Bucket>my-bucket</Bucket>
  <Key>dir/video.mp4</Key>
  <UploadId>  up-123&amp;456  </UploadId>
</InitiateMultipartUploadResult>
''';
      expect(parseS3UploadIdFromXml(xml), 'up-123&456');
      expect(parseS3UploadIdFromXml('<Invalid/>'), isNull);

      final completeXml = buildS3CompleteMultipartXml({
        2: '"etag2"',
        1: '"etag1"',
      });
      expect(
        completeXml,
        '<CompleteMultipartUpload>'
        '<Part><PartNumber>1</PartNumber><ETag>"etag1"</ETag></Part>'
        '<Part><PartNumber>2</PartNumber><ETag>"etag2"</ETag></Part>'
        '</CompleteMultipartUpload>',
      );
    });

    test('S3SubTaskMeta round-trips cleanly', () {
      final raw = const S3SubTaskMeta(
        phase: S3SubTaskPhase.uploadPart,
        uploadId: 'u1',
        partNumber: 3,
        startByte: 100,
        endByte: 199,
        totalBytes: 500,
        attempt: 2,
      ).toJsonString();
      final parsed = S3SubTaskMeta.tryParse(raw);
      expect(parsed, isNotNull);
      expect(parsed!.phase, S3SubTaskPhase.uploadPart);
      expect(parsed.uploadId, 'u1');
      expect(parsed.partNumber, 3);
      expect(parsed.startByte, 100);
      expect(parsed.endByte, 199);
      expect(parsed.totalBytes, 500);
      expect(parsed.attempt, 2);
      expect(S3SubTaskMeta.tryParse('not json'), isNull);
    });
  });

  group('S3MultipartLogicalTaskHandler', () {
    late HttpServer server;
    late int port;
    late Directory tempRoot;
    late Map<String, String> baseDirs;
    late LogicalTaskCoordinator coordinator;
    final statuses = <TaskStatusUpdate>[];
    final progresses = <TaskProgressUpdate>[];
    final completersById = <String, Completer<TaskStatusUpdate>>{};
    final inFlightClients = <String, HttpClientRequest>{};

    late Map<String, Map<int, ({List<int> bytes, String etag})>> uploads;
    late Map<String, List<int>> assembledObjects;
    late Map<int, int> partUploadCalls;
    var activePuts = 0;
    var maxConcurrentPuts = 0;
    var delayPuts = false;
    var omitEtag = false;
    var nextUploadNum = 0;

    setUp(() async {
      _resignCounts.clear();
      statuses.clear();
      progresses.clear();
      completersById.clear();
      inFlightClients.clear();
      uploads = {};
      assembledObjects = {};
      partUploadCalls = {};
      activePuts = 0;
      maxConcurrentPuts = 0;
      delayPuts = false;
      omitEtag = false;
      nextUploadNum = 0;

      tempRoot = await Directory.systemTemp.createTemp('s3_unit_');
      final docsDir = Directory(p.join(tempRoot.path, 'docs'))..createSync();
      final supportDir = Directory(p.join(tempRoot.path, 'support'))
        ..createSync();
      final tempDir = Directory(p.join(tempRoot.path, 'tmp'))..createSync();
      final libDir = Directory(p.join(tempRoot.path, 'lib'))..createSync();
      baseDirs = {
        BaseDirectory.applicationDocuments.index.toString(): docsDir.path,
        BaseDirectory.applicationSupport.index.toString(): supportDir.path,
        BaseDirectory.temporary.index.toString(): tempDir.path,
        BaseDirectory.applicationLibrary.index.toString(): libDir.path,
      };

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) async {
        final key = req.uri.path;
        final query = req.uri.queryParameters;

        if (req.method == 'POST' && query.containsKey('uploads')) {
          await req.drain<void>();
          final uploadId = 'up-${++nextUploadNum}';
          uploads[uploadId] = {};
          req.response
            ..statusCode = 200
            ..headers.set('Content-Type', 'application/xml')
            ..write(
              '<InitiateMultipartUploadResult>'
              '<UploadId>$uploadId</UploadId>'
              '</InitiateMultipartUploadResult>',
            );
          await req.response.close();
          return;
        }

        if (req.method == 'PUT') {
          if (query['sig'] == 'expired') {
            await req.drain<void>();
            req.response
              ..statusCode = 403
              ..write('<Error><Code>AccessDenied</Code></Error>');
            await req.response.close();
            return;
          }
          final uploadId = query['uploadId'] ?? 'presigned';
          final partNum = int.parse(query['partNumber']!);
          partUploadCalls[partNum] = (partUploadCalls[partNum] ?? 0) + 1;
          uploads.putIfAbsent(uploadId, () => {});
          activePuts++;
          if (activePuts > maxConcurrentPuts) {
            maxConcurrentPuts = activePuts;
          }
          try {
            if (delayPuts) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
            final body = await req.fold<List<int>>(
              <int>[],
              (prev, chunk) => prev..addAll(chunk),
            );
            final etag = '"etag-$partNum-${body.length}"';
            uploads[uploadId]![partNum] = (bytes: body, etag: etag);
            req.response.statusCode = 200;
            if (!omitEtag) {
              req.response.headers.set('ETag', etag);
            }
            await req.response.close();
          } finally {
            activePuts--;
          }
          return;
        }

        if (req.method == 'POST' && query.containsKey('uploadId')) {
          final uploadId = query['uploadId']!;
          final body = await utf8.decodeStream(req);
          final parts = uploads[uploadId];
          if (parts == null) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          final matches = RegExp(
            r'<Part><PartNumber>(\d+)</PartNumber><ETag>([^<]+)</ETag></Part>',
          ).allMatches(body);
          final assembled = <int>[];
          for (final m in matches) {
            final num = int.parse(m.group(1)!);
            final etag = m.group(2)!;
            final stored = parts[num];
            if (stored == null || stored.etag != etag) {
              req.response.statusCode = 400;
              await req.response.close();
              return;
            }
            assembled.addAll(stored.bytes);
          }
          assembledObjects[key] = assembled;
          req.response
            ..statusCode = 200
            ..headers.set('Content-Type', 'application/xml')
            ..write(
              '<CompleteMultipartUploadResult><Key>$key</Key></CompleteMultipartUploadResult>',
            );
          await req.response.close();
          return;
        }

        req.response.statusCode = 404;
        await req.response.close();
      });

      coordinator = LogicalTaskCoordinator(
        enqueueSubTask: (subTask, {resumeData}) async {
          unawaited(() async {
            final client = HttpClient();
            try {
              var effectiveTask = subTask;
              final onStart = effectiveTask.options?.onTaskStartCallBack;
              if (onStart != null) {
                final modified = await onStart(effectiveTask);
                if (modified != null) {
                  effectiveTask = effectiveTask.copyWith(
                    url: modified.url,
                    headers: modified.headers,
                  );
                }
              }
              final request = await client.openUrl(
                effectiveTask.httpRequestMethod,
                Uri.parse(effectiveTask.url),
              );
              inFlightClients[subTask.taskId] = request;
              for (final entry in effectiveTask.headers.entries) {
                if (effectiveTask is UploadTask &&
                    (entry.key.toLowerCase() == 'range' ||
                        entry.key.toLowerCase() == 'content-disposition')) {
                  continue;
                }
                request.headers.set(entry.key, entry.value);
              }
              if (effectiveTask is UploadTask) {
                final filePath = p.join(
                  baseDirs[effectiveTask.baseDirectory.index.toString()]!,
                  effectiveTask.directory,
                  effectiveTask.filename,
                );
                final bytes = await File(filePath).readAsBytes();
                final match = RegExp(r'bytes=(\d+)-(\d*)')
                    .firstMatch(effectiveTask.headers['Range']!)!;
                final start = int.parse(match.group(1)!);
                final end = int.parse(match.group(2)!);
                final slice = bytes.sublist(start, end + 1);
                request.headers.set('Content-Type', effectiveTask.mimeType);
                request.contentLength = slice.length;
                request.add(slice);
              } else if (effectiveTask is DataTask &&
                  effectiveTask.post != null) {
                final postBytes = utf8.encode(effectiveTask.post!);
                request.contentLength = postBytes.length;
                request.add(postBytes);
              }

              final response = await request.close();
              final body = await utf8.decodeStream(response);
              final respHeaders = <String, String>{};
              response.headers.forEach((name, values) {
                respHeaders[name.toLowerCase()] = values.join(', ');
              });
              final statusCode = response.statusCode;
              if (statusCode >= 200 && statusCode <= 206) {
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(
                    subTask,
                    TaskStatus.complete,
                    null,
                    body,
                    respHeaders,
                    statusCode,
                  ),
                );
              } else {
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(
                    subTask,
                    TaskStatus.failed,
                    TaskHttpException('HTTP $statusCode', statusCode),
                    body,
                    respHeaders,
                    statusCode,
                  ),
                );
              }
            } catch (_) {
              // Aborted during pause/cancel
            } finally {
              inFlightClients.remove(subTask.taskId);
              client.close(force: true);
            }
          }());
          return true;
        },
        pauseSubTask: (subTask) async {
          inFlightClients[subTask.taskId]?.abort();
          return true;
        },
        cancelSubTasks: (ids) async {
          for (final id in ids) {
            inFlightClients.remove(id)?.abort();
          }
          return true;
        },
        emitStatusUpdate: (u) {
          statuses.add(u);
          if (u.status.isFinalState) {
            completersById[u.task.taskId]?.complete(u);
          }
        },
        emitProgressUpdate: progresses.add,
        emitCanResume: (_, _) {},
        baseDirectoriesProvider: () async => baseDirs,
        retryDelayCalculator: (_, _) => const Duration(milliseconds: 10),
      );
      coordinator.registerHandler(s3Protocol, s3LogicalTaskHandlerFactory);
    });

    tearDown(() async {
      coordinator.clear();
      await server.close(force: true);
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<TaskStatusUpdate> runS3Task(LogicalTask task) async {
      final completer = Completer<TaskStatusUpdate>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);
      return completer.future.timeout(const Duration(seconds: 10));
    }

    test(
      'executes 3-phase multipart upload with bounded concurrency',
      () async {
        delayPuts = true;
        final payload = List<int>.generate(2500, (i) => (i * 31) & 0xff);
        final filePath = p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'video.mp4',
        );
        await File(filePath).writeAsBytes(payload);

        final task = S3MultipartUploadTask.create(
          url: 'http://127.0.0.1:$port/bucket/video.mp4',
          filename: 'video.mp4',
          partSize: 500,
          maxConcurrentParts: 2,
        );
        final result = await runS3Task(task);
        expect(result.status, TaskStatus.complete);
        expect(maxConcurrentPuts, lessThanOrEqualTo(2));
        expect(maxConcurrentPuts, equals(2));
        expect(assembledObjects['/bucket/video.mp4'], equals(payload));
        expect(result.responseBody, contains('CompleteMultipartUploadResult'));
      },
    );

    test('supports pre-signed partUrls & completeUpload=false returning part ETags', () async {
      final payload = List<int>.generate(1200, (i) => i & 0xff);
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'presigned.bin',
      );
      await File(filePath).writeAsBytes(payload);

      final task = S3MultipartUploadTask.create(
        url: 'http://127.0.0.1:$port/bucket/presigned.bin',
        filename: 'presigned.bin',
        uploadId: 'pre-up-99',
        partSize: 500,
        completeUpload: false,
        partUrls: [
          'http://127.0.0.1:$port/bucket/presigned.bin?partNumber=1&uploadId=pre-up-99',
          'http://127.0.0.1:$port/bucket/presigned.bin?partNumber=2&uploadId=pre-up-99',
          'http://127.0.0.1:$port/bucket/presigned.bin?partNumber=3&uploadId=pre-up-99',
        ],
      );
      final result = await runS3Task(task);
      expect(result.status, TaskStatus.complete);
      final summary = jsonDecode(result.responseBody!) as Map<String, dynamic>;
      expect(summary['uploadId'], 'pre-up-99');
      expect(summary['parts'], hasLength(3));
      expect(assembledObjects, isEmpty);
    });

    test('re-signs expired pre-signed URLs (403) via TaskOptions.onTaskStart on retry', () async {
      final payload = List<int>.generate(1000, (i) => (i + 7) & 0xff);
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'resign.bin',
      );
      await File(filePath).writeAsBytes(payload);

      final baseTask = S3MultipartUploadTask.create(
        url: 'http://127.0.0.1:$port/bucket/resign.bin',
        filename: 'resign.bin',
        partSize: 500,
        subTaskRetries: 2,
        options: TaskOptions(onTaskStart: _resigningOnTaskStart),
      );
      final fastTask = baseTask.copyWith(
        protocolData: {...baseTask.protocolData, 'retryBaseDelayMillis': 5},
      );
      final result = await runS3Task(fastTask);
      expect(result.status, TaskStatus.complete);
      expect(assembledObjects['/bucket/resign.bin'], equals(payload));
      expect(_resignCounts.values.every((count) => count == 2), isTrue);
    });

    test(
      'pause and resume does not re-upload already completed parts',
      () async {
        delayPuts = true;
        final payload = List<int>.generate(2000, (i) => i % 199);
        final filePath = p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'pause_s3.bin',
        );
        await File(filePath).writeAsBytes(payload);

        final task = S3MultipartUploadTask.create(
          url: 'http://127.0.0.1:$port/bucket/pause_s3.bin',
          filename: 'pause_s3.bin',
          partSize: 500,
          maxConcurrentParts: 1,
        );
        final completer = Completer<TaskStatusUpdate>();
        completersById[task.taskId] = completer;
        expect(await coordinator.enqueue(task), isTrue);

        await Future<void>.delayed(const Duration(milliseconds: 90));
        expect(await coordinator.pause(task.taskId), isTrue);
        expect(statuses.any((s) => s.status == TaskStatus.paused), isTrue);

        delayPuts = false;
        expect(await coordinator.resume(task), isTrue);
        final result = await completer.future.timeout(
          const Duration(seconds: 10),
        );
        expect(result.status, TaskStatus.complete);
        expect(assembledObjects['/bucket/pause_s3.bin'], equals(payload));
        expect(partUploadCalls[1], equals(1));
      },
    );

    test(
      'fails cleanly on missing ETag, insufficient partUrls, or missing file',
      () async {
        final filePath = p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'small.bin',
        );
        await File(filePath).writeAsBytes([1, 2, 3, 4, 5]);

        omitEtag = true;
        final noEtagTask = S3MultipartUploadTask.create(
          url: 'http://127.0.0.1:$port/bucket/small.bin',
          filename: 'small.bin',
          partSize: 5,
        );
        final r1 = await runS3Task(noEtagTask);
        expect(r1.status, TaskStatus.failed);
        expect(r1.exception?.description, contains('ETag'));
        omitEtag = false;

        final fewUrlsTask = S3MultipartUploadTask.create(
          url: 'http://127.0.0.1:$port/bucket/small.bin',
          filename: 'small.bin',
          partSize: 2,
          partUrls: ['http://127.0.0.1:$port/p1'],
        );
        final r2 = await runS3Task(fewUrlsTask);
        expect(r2.status, TaskStatus.failed);
        expect(r2.exception?.description, contains('Insufficient S3 partUrls'));

        final missingFileTask = S3MultipartUploadTask.create(
          url: 'http://127.0.0.1:$port/bucket/missing.bin',
          filename: 'missing.bin',
        );
        final r3 = await runS3Task(missingFileTask);
        expect(r3.status, TaskStatus.failed);
        expect(r3.exception, isA<TaskFileSystemException>());
      },
    );
  });
}
