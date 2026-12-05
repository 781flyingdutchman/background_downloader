import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/gcs.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:background_downloader/src/upload_protocols/upload_protocol_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('GCS helpers', () {
    test('parseByteRangeEnd extracts upper bound', () {
      expect(parseByteRangeEnd('bytes=0-5242879'), 5242879);
      expect(parseByteRangeEnd('BYTES=0-0'), 0);
      expect(parseByteRangeEnd(null), isNull);
      expect(parseByteRangeEnd('invalid'), isNull);
    });
  });

  group('GcsLogicalTaskHandler', () {
    late HttpServer server;
    late int port;
    late Directory tempRoot;
    late Map<String, String> baseDirs;
    late LogicalTaskCoordinator coordinator;
    final statuses = <TaskStatusUpdate>[];
    final progresses = <TaskProgressUpdate>[];
    final completersById = <String, Completer<TaskStatusUpdate>>{};
    final inFlightClients = <String, HttpClientRequest>{};

    late Map<
      String,
      ({int? length, List<int> data, Map<String, dynamic>? meta})
    >
    sessions;
    late Set<String> failOnceSeen;
    var nextSession = 0;
    var delayChunks = false;
    var failOnceMode = ''; // '', 'uncommitted', 'committed'
    var return410 = false;

    setUp(() async {
      statuses.clear();
      progresses.clear();
      completersById.clear();
      inFlightClients.clear();
      sessions = {};
      failOnceSeen = {};
      nextSession = 0;
      delayChunks = false;
      failOnceMode = '';
      return410 = false;

      tempRoot = await Directory.systemTemp.createTemp('gcs_unit_');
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
        final path = req.uri.path;
        if (path == '/upload' && req.method == 'POST') {
          if (req.uri.queryParameters['uploadType'] != 'resumable') {
            req.response.statusCode = 400;
            await req.response.close();
            return;
          }
          final body = await utf8.decodeStream(req);
          final meta = body.isEmpty
              ? null
              : jsonDecode(body) as Map<String, dynamic>;
          final len = int.tryParse(
            req.headers.value('X-Upload-Content-Length') ?? '',
          );
          final sid = 'gs${++nextSession}';
          sessions[sid] = (length: len, data: [], meta: meta);
          req.response
            ..statusCode = 200
            ..headers.set('Location', '/session/$sid');
          await req.response.close();
          return;
        }

        if (path.startsWith('/session/') && req.method == 'PUT') {
          if (return410) {
            await req.drain<void>();
            req.response.statusCode = 410;
            await req.response.close();
            return;
          }
          final sid = path.substring('/session/'.length);
          final sess = sessions[sid];
          if (sess == null) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          if (delayChunks) {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          final contentRange = req.headers.value('Content-Range') ?? '';
          final body = await req.fold<List<int>>(
            <int>[],
            (prev, chunk) => prev..addAll(chunk),
          );
          if (contentRange.trim() == 'bytes */0') {
            req.response
              ..statusCode = 200
              ..headers.set('Content-Type', 'application/json')
              ..write(jsonEncode({'name': sid, 'size': '0'}));
            await req.response.close();
            return;
          }
          final m = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$')
              .firstMatch(contentRange.trim());
          if (m == null) {
            req.response.statusCode = 400;
            await req.response.close();
            return;
          }
          final start = int.parse(m.group(1)!);
          final end = int.parse(m.group(2)!);
          final total = m.group(3)! == '*'
              ? sess.length
              : int.parse(m.group(3)!);

          if (failOnceMode.isNotEmpty && failOnceSeen.add(sid)) {
            if (failOnceMode == 'committed' && start == sess.data.length) {
              sess.data.addAll(body);
            }
            req.response.statusCode = 503;
            await req.response.close();
            return;
          }

          if (end + 1 > sess.data.length) {
            sess.data.addAll(body.sublist(sess.data.length - start));
          }
          if (total == null || sess.data.length < total) {
            req.response
              ..statusCode = 308
              ..headers.set('Range', 'bytes=0-${sess.data.length - 1}');
            await req.response.close();
            return;
          }
          req.response
            ..statusCode = 200
            ..headers.set('Content-Type', 'application/json')
            ..write(
              jsonEncode({
                'name': sid,
                'size': '${sess.data.length}',
                'metadata': sess.meta,
              }),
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
              final request = await client.openUrl(
                subTask.httpRequestMethod,
                Uri.parse(subTask.url),
              );
              inFlightClients[subTask.taskId] = request;
              for (final entry in subTask.headers.entries) {
                if (subTask is UploadTask &&
                    (entry.key.toLowerCase() == 'range' ||
                        entry.key.toLowerCase() == 'content-disposition')) {
                  continue;
                }
                request.headers.set(entry.key, entry.value);
              }
              if (subTask is UploadTask) {
                final filePath = p.join(
                  baseDirs[subTask.baseDirectory.index.toString()]!,
                  subTask.directory,
                  subTask.filename,
                );
                final bytes = await File(filePath).readAsBytes();
                final match = RegExp(r'bytes=(\d+)-(\d*)')
                    .firstMatch(subTask.headers['Range']!)!;
                final start = int.parse(match.group(1)!);
                final end = int.parse(match.group(2)!);
                final slice = bytes.sublist(start, end + 1);
                request.headers.set('Content-Type', subTask.mimeType);
                request.contentLength = slice.length;
                request.add(slice);
              } else if (subTask is DataTask && subTask.post != null) {
                final postBytes = utf8.encode(subTask.post!);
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
              } else if (statusCode == 404) {
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(
                    subTask,
                    TaskStatus.notFound,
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
      coordinator.registerHandler(gcsProtocol, gcsLogicalTaskHandlerFactory);
    });

    tearDown(() async {
      coordinator.clear();
      await server.close(force: true);
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<TaskStatusUpdate> runGcsTask(LogicalTask task) async {
      final completer = Completer<TaskStatusUpdate>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);
      return completer.future.timeout(const Duration(seconds: 10));
    }

    test(
      'initiates resumable session and uploads chunks via 308 + Range',
      () async {
        final payload = List<int>.generate(2500, (i) => (i * 13) & 0xff);
        final filePath = p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'gcs_video.mp4',
        );
        await File(filePath).writeAsBytes(payload);

        final task = GcsUploadTask.create(
          url: 'http://127.0.0.1:$port/upload?uploadType=resumable',
          filename: 'gcs_video.mp4',
          chunkSize: 1000,
          objectMetadata: {'name': 'gcs_video.mp4', 'cacheControl': 'no-cache'},
        );
        final result = await runGcsTask(task);
        expect(result.status, TaskStatus.complete);
        expect(sessions['gs1']?.data, equals(payload));
        expect(sessions['gs1']?.meta?['name'], 'gcs_video.mp4');
        final responseJson =
            jsonDecode(result.responseBody!) as Map<String, dynamic>;
        expect(responseJson['size'], '2500');
        expect(progresses.last.progress, 1.0);
      },
    );

    test('supports isSessionUri=true skipping POST initiation', () async {
      final payload = utf8.encode('direct-session-payload');
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'direct.bin',
      );
      await File(filePath).writeAsBytes(payload);
      sessions['direct1'] = (length: payload.length, data: [], meta: null);

      final task = GcsUploadTask.create(
        url: 'http://127.0.0.1:$port/session/direct1',
        filename: 'direct.bin',
        isSessionUri: true,
        chunkSize: 10,
      );
      final result = await runGcsTask(task);
      expect(result.status, TaskStatus.complete);
      expect(sessions['direct1']?.data, equals(payload));
    });

    test(
      'recovers from transient 503 (uncommitted & commit_before_fail)',
      () async {
        for (final mode in ['uncommitted', 'committed']) {
          failOnceMode = mode;
          failOnceSeen.clear();
          final payload = List<int>.generate(1600, (i) => (i + 5) & 0xff);
          final filePath = p.join(
            baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
            'retry_$mode.bin',
          );
          await File(filePath).writeAsBytes(payload);

          final baseTask = GcsUploadTask.create(
            url: 'http://127.0.0.1:$port/upload?uploadType=resumable',
            filename: 'retry_$mode.bin',
            chunkSize: 600,
            subTaskRetries: 2,
          );
          final fastTask = baseTask.copyWith(
            protocolData: {...baseTask.protocolData, 'retryBaseDelayMillis': 5},
          );
          final result = await runGcsTask(fastTask);
          expect(result.status, TaskStatus.complete);
          final sid = 'gs$nextSession';
          expect(sessions[sid]?.data, equals(payload));
        }
      },
    );

    test('pause and resume continues cleanly', () async {
      delayChunks = true;
      final payload = List<int>.generate(2400, (i) => i & 0xff);
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'pause_gcs.bin',
      );
      await File(filePath).writeAsBytes(payload);

      final task = GcsUploadTask.create(
        url: 'http://127.0.0.1:$port/upload?uploadType=resumable',
        filename: 'pause_gcs.bin',
        chunkSize: 600,
      );
      final completer = Completer<TaskStatusUpdate>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(await coordinator.pause(task.taskId), isTrue);
      expect(statuses.any((s) => s.status == TaskStatus.paused), isTrue);

      delayChunks = false;
      expect(await coordinator.resume(task), isTrue);
      final result = await completer.future.timeout(
        const Duration(seconds: 10),
      );
      expect(result.status, TaskStatus.complete);
      expect(sessions['gs1']?.data, equals(payload));
    });

    test('0-byte file completes via PUT Content-Range: bytes */0', () async {
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'empty_gcs.bin',
      );
      await File(filePath).writeAsBytes(const []);

      final task = GcsUploadTask.create(
        url: 'http://127.0.0.1:$port/upload?uploadType=resumable',
        filename: 'empty_gcs.bin',
      );
      final result = await runGcsTask(task);
      expect(result.status, TaskStatus.complete);
      expect(jsonDecode(result.responseBody!)['size'], '0');
    });

    test('410 Gone fails immediately without retrying', () async {
      return410 = true;
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'gone.bin',
      );
      await File(filePath).writeAsBytes([1, 2, 3, 4]);
      sessions['gone1'] = (length: 4, data: [], meta: null);

      final task = GcsUploadTask.create(
        url: 'http://127.0.0.1:$port/session/gone1',
        filename: 'gone.bin',
        isSessionUri: true,
        subTaskRetries: 3,
      );
      final result = await runGcsTask(task);
      expect(result.status, TaskStatus.failed);
      expect((result.exception as TaskHttpException).httpResponseCode, 410);
    });
  });
}
