import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:background_downloader/src/upload_protocols/upload_protocol_utils.dart';
import 'package:background_downloader/tus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

@pragma('vm:entry-point')
Future<Task?> _dummyOnTaskStart(Task task) async => task;

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _dummyBeforeStart(Task task) async => null;

@pragma('vm:entry-point')
Future<void> _dummyOnFinished(TaskStatusUpdate update) async {}

@pragma('vm:entry-point')
Future<Task?> _dummyOnAuth(Task task) async => task;

void main() {
  group('TUS helpers & options forwarding', () {
    test('encodeTusMetadata formats keys and base64 values', () {
      expect(encodeTusMetadata({}), isEmpty);
      final encoded = encodeTusMetadata({
        'filename': 'hello.txt',
        'isEmpty': '',
      });
      expect(
        encoded,
        'filename ${base64Encode(utf8.encode('hello.txt'))},isEmpty',
      );
      expect(
        () => encodeTusMetadata({'bad key': 'value'}),
        throwsArgumentError,
      );
      expect(
        () => encodeTusMetadata({'bad,key': 'value'}),
        throwsArgumentError,
      );
    });

    test(
      'subTaskOptionsFor keeps auth & onTaskStart and strips parent-only',
      () {
        final parent = TaskOptions(
          beforeTaskStart: _dummyBeforeStart,
          onTaskStart: _dummyOnTaskStart,
          onTaskFinished: _dummyOnFinished,
          auth: Auth(accessToken: 'tok', onAuth: _dummyOnAuth),
          earliestStartTime: DateTime.utc(2030, 1, 1),
          startAfterTaskIds: const ['dep1'],
          startAfterRequires: TaskStatus.complete,
        );
        final child = subTaskOptionsFor(parent);
        expect(child, isNotNull);
        expect(child!.auth?.accessToken, 'tok');
        expect(child.auth?.hasOnAuthCallback, isTrue);
        expect(child.onTaskStartCallBack, isNotNull);
        expect(child.beforeTaskStartCallBack, isNull);
        expect(child.onTaskFinishedCallBack, isNull);
        expect(child.earliestStartTime, isNull);
        expect(child.startAfterTaskIds, isNull);
        expect(child.startAfterRequires, isNull);
        expect(subTaskOptionsFor(null), isNull);
      },
    );
  });

  group('TusLogicalTaskHandler', () {
    late HttpServer server;
    late int port;
    late Directory tempRoot;
    late Map<String, String> baseDirs;
    late LogicalTaskCoordinator coordinator;
    final statuses = <TaskStatusUpdate>[];
    final progresses = <TaskProgressUpdate>[];
    final completersById = <String, Completer<TaskStatusUpdate>>{};
    final inFlightClients = <String, HttpClientRequest>{};

    // Mock TUS server state
    late Map<String, List<int>> storedUploads;
    late Map<String, String> storedMetadata;
    late Set<String> failOnceSeen;
    var nextId = 0;
    var delayPatch = false;
    var partialFailOnce = false;

    setUp(() async {
      statuses.clear();
      progresses.clear();
      completersById.clear();
      inFlightClients.clear();
      storedUploads = {};
      storedMetadata = {};
      failOnceSeen = {};
      nextId = 0;
      delayPatch = false;
      partialFailOnce = false;

      tempRoot = await Directory.systemTemp.createTemp('tus_unit_');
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
        if (path == '/files' && req.method == 'POST') {
          if (req.headers.value('Tus-Resumable') != '1.0.0') {
            req.response.statusCode = 412;
            await req.response.close();
            return;
          }
          await req.drain<void>();
          final id = 'u${++nextId}';
          storedUploads[id] = [];
          storedMetadata[id] = req.headers.value('Upload-Metadata') ?? '';
          req.response
            ..statusCode = 201
            ..headers.set('Location', '/files/$id')
            ..headers.set('Tus-Resumable', '1.0.0')
            ..headers.set('Upload-Offset', '0');
          await req.response.close();
          return;
        }
        if (path.startsWith('/files/')) {
          final id = path.substring('/files/'.length);
          final buf = storedUploads[id];
          if (buf == null) {
            req.response.statusCode = 404;
            await req.response.close();
            return;
          }
          if (req.method == 'HEAD') {
            req.response
              ..statusCode = 200
              ..headers.set('Tus-Resumable', '1.0.0')
              ..headers.set('Upload-Offset', '${buf.length}');
            await req.response.close();
            return;
          }
          if (req.method == 'PATCH') {
            if (req.headers.value('Content-Type') !=
                'application/offset+octet-stream') {
              req.response.statusCode = 415;
              await req.response.close();
              return;
            }
            final offset =
                int.tryParse(req.headers.value('Upload-Offset') ?? '') ?? -1;
            final body = await req.fold<List<int>>(
              <int>[],
              (prev, chunk) => prev..addAll(chunk),
            );
            if (delayPatch) {
              await Future<void>.delayed(const Duration(milliseconds: 50));
            }
            if (partialFailOnce && failOnceSeen.add('partial:$id')) {
              if (offset == buf.length && body.length > 1) {
                buf.addAll(body.sublist(0, body.length ~/ 2));
              }
              req.response.statusCode = 500;
              await req.response.close();
              return;
            }
            if (offset != buf.length) {
              req.response.statusCode = 409;
              await req.response.close();
              return;
            }
            buf.addAll(body);
            req.response
              ..statusCode = 204
              ..headers.set('Tus-Resumable', '1.0.0')
              ..headers.set('Upload-Offset', '${buf.length}');
            await req.response.close();
            return;
          }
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
                var start = 0;
                var end = bytes.length - 1;
                final rangeHeader = effectiveTask.headers['Range'];
                if (rangeHeader != null) {
                  final match = RegExp(r'bytes=(\d+)-(\d*)')
                      .firstMatch(rangeHeader)!;
                  start = int.parse(match.group(1)!);
                  if (match.group(2)!.isNotEmpty) {
                    end = int.parse(match.group(2)!);
                  }
                }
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
      coordinator.registerHandler(tusProtocol, tusLogicalTaskHandlerFactory);
    });

    tearDown(() async {
      coordinator.clear();
      await server.close(force: true);
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<TaskStatusUpdate> runTusTask(LogicalTask task) async {
      final completer = Completer<TaskStatusUpdate>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);
      return completer.future.timeout(const Duration(seconds: 10));
    }

    test('uploads file via POST + multi-chunk PATCH with metadata', () async {
      final payload = List<int>.generate(2500, (i) => (i * 17) & 0xff);
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'sample.bin',
      );
      await File(filePath).writeAsBytes(payload);

      final task = TusUploadTask.create(
        url: 'http://127.0.0.1:$port/files',
        filename: 'sample.bin',
        chunkSize: 1000,
        uploadMetadata: {'filename': 'sample.bin', 'kind': 'video'},
      );
      final result = await runTusTask(task);
      expect(result.status, TaskStatus.complete);
      expect(storedUploads['u1'], equals(payload));
      expect(
        storedMetadata['u1'],
        encodeTusMetadata({'filename': 'sample.bin', 'kind': 'video'}),
      );
      expect(result.responseHeaders?['location'], endsWith('/files/u1'));
      expect(progresses.any((p) => p.progress > 0 && p.progress < 1), isTrue);
      expect(progresses.last.progress, 1.0);
    });

    test(
      'createUpload=false probes HEAD offset and uploads remainder',
      () async {
        final payload = utf8.encode('0123456789ABCDEFGHIJ');
        final filePath = p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'resume.bin',
        );
        await File(filePath).writeAsBytes(payload);
        storedUploads['pre1'] = List<int>.from(payload.sublist(0, 7));

        final task = TusUploadTask.create(
          url: 'http://127.0.0.1:$port/files/pre1',
          filename: 'resume.bin',
          createUpload: false,
          chunkSize: 5,
        );
        final result = await runTusTask(task);
        expect(result.status, TaskStatus.complete);
        expect(storedUploads['pre1'], equals(payload));
      },
    );

    test(
      'recovers from mid-chunk partial failure via HEAD offset check',
      () async {
        partialFailOnce = true;
        final payload = List<int>.generate(1500, (i) => i % 251);
        final filePath = p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'partial.bin',
        );
        await File(filePath).writeAsBytes(payload);

        final baseTask = TusUploadTask.create(
          url: 'http://127.0.0.1:$port/files',
          filename: 'partial.bin',
          chunkSize: 600,
          subTaskRetries: 2,
        );
        final fastRetryTask = baseTask.copyWith(
          protocolData: {...baseTask.protocolData, 'retryBaseDelayMillis': 5},
        );
        final result = await runTusTask(fastRetryTask);
        expect(result.status, TaskStatus.complete);
        expect(storedUploads['u1'], equals(payload));
      },
    );

    test('pause and resume checks HEAD offset and finishes cleanly', () async {
      delayPatch = true;
      final payload = List<int>.generate(2400, (i) => (i + 3) & 0xff);
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'pause.bin',
      );
      await File(filePath).writeAsBytes(payload);

      final task = TusUploadTask.create(
        url: 'http://127.0.0.1:$port/files',
        filename: 'pause.bin',
        chunkSize: 600,
      );
      final completer = Completer<TaskStatusUpdate>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(await coordinator.pause(task.taskId), isTrue);
      expect(statuses.any((s) => s.status == TaskStatus.paused), isTrue);

      delayPatch = false;
      expect(await coordinator.resume(task), isTrue);
      final result = await completer.future.timeout(
        const Duration(seconds: 10),
      );
      expect(result.status, TaskStatus.complete);
      expect(storedUploads['u1'], equals(payload));
    });

    test('0-byte file completes immediately after POST creation', () async {
      final filePath = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'empty.bin',
      );
      await File(filePath).writeAsBytes(const []);

      final task = TusUploadTask.create(
        url: 'http://127.0.0.1:$port/files',
        filename: 'empty.bin',
      );
      final result = await runTusTask(task);
      expect(result.status, TaskStatus.complete);
      expect(storedUploads['u1'], isEmpty);
    });

    test('fails cleanly on invalid URL or missing file', () async {
      final badUrl = TusUploadTask.create(
        url: 'ftp://not-http/files',
        filename: 'missing.bin',
      );
      final r1 = await runTusTask(badUrl);
      expect(r1.status, TaskStatus.failed);
      expect(r1.exception, isA<TaskUrlException>());

      final missingFile = TusUploadTask.create(
        url: 'http://127.0.0.1:$port/files',
        filename: 'does_not_exist.bin',
      );
      final r2 = await runTusTask(missingFile);
      expect(r2.status, TaskStatus.failed);
      expect(r2.exception, isA<TaskFileSystemException>());
    });
  });
}
