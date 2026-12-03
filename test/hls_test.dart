import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/hls.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('M3u8Parser', () {
    test('parses master playlist and selects variants', () {
      const content = '''
\uFEFF#EXTM3U
#EXT-X-VERSION:4
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="audio/en.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,AVERAGE-BANDWIDTH=750000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",FRAME-RATE=30.000,AUDIO="aac"
low/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2"
/cdn/high/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=854x480
https://other.cdn.example/mid.m3u8
''';
      final parsed = M3u8Parser.parse(
        content,
        Uri.parse('https://example.com/live/master.m3u8'),
      );
      expect(parsed, isA<M3u8MasterPlaylist>());
      final master = parsed as M3u8MasterPlaylist;
      expect(master.mediaRenditions, hasLength(1));
      expect(
        master.mediaRenditions.first.uri,
        Uri.parse('https://example.com/live/audio/en.m3u8'),
      );
      expect(master.variants, hasLength(3));
      expect(master.variants[0].codecs, 'avc1.4d401e,mp4a.40.2');
      expect(
        master.variants[0].uri,
        Uri.parse('https://example.com/live/low/index.m3u8'),
      );
      expect(
        master.variants[1].uri,
        Uri.parse('https://example.com/cdn/high/index.m3u8'),
      );
      expect(
        master.variants[2].uri,
        Uri.parse('https://other.cdn.example/mid.m3u8'),
      );

      expect(M3u8Parser.selectVariant(master).bandwidth, 2400000);
      expect(
        M3u8Parser.selectVariant(
          master,
          selection: HlsVariantSelection.lowestBandwidth,
        ).bandwidth,
        800000,
      );
      expect(
        M3u8Parser.selectVariant(
          master,
          selection: HlsVariantSelection.closestBandwidth,
          targetBandwidth: 1400000,
        ).bandwidth,
        1500000,
      );
    });

    test(
      'parses media playlist with key, map, byteranges, and rewrites locally',
      () {
        const content = '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:4
#EXT-X-MEDIA-SEQUENCE:10
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-MAP:URI="init.mp4",BYTERANGE="100@0"
#EXT-X-KEY:METHOD=AES-128,URI="keys/k1.bin",IV=0x00000001
#EXTINF:2.5,seg zero
#EXT-X-BYTERANGE:500@100
packed.ts
#EXT-X-DISCONTINUITY
#EXT-X-KEY:METHOD=NONE
#EXTINF:3.5,seg one
#EXT-X-BYTERANGE:400
packed.ts
#EXT-X-ENDLIST
''';
        final base = Uri.parse('https://example.com/vod/media.m3u8');
        final parsed = M3u8Parser.parse(content, base) as M3u8MediaPlaylist;
        expect(parsed.isVod, isTrue);
        expect(parsed.mediaSequence, 10);
        expect(parsed.segments, hasLength(2));

        final s0 = parsed.segments[0];
        expect(s0.sequence, 10);
        expect(s0.duration, 2.5);
        expect(s0.initMap?.uri, Uri.parse('https://example.com/vod/init.mp4'));
        expect(s0.initMap?.byteRange?.length, 100);
        expect(s0.key?.method, 'AES-128');
        expect(s0.key?.uri, Uri.parse('https://example.com/vod/keys/k1.bin'));
        expect(s0.byteRange?.length, 500);
        expect(s0.byteRange?.offset, 100);

        final s1 = parsed.segments[1];
        expect(s1.discontinuity, isTrue);
        expect(s1.key, isNull);
        expect(s1.byteRange?.length, 400);
        expect(s1.byteRange?.offset, 600);

        final rewritten = M3u8Parser.rewriteMediaPlaylist(
          content,
          base,
          segmentLocalUris: ['out_seg_0.ts', 'out_seg_1.ts'],
          keyUriMap: {'https://example.com/vod/keys/k1.bin': 'out_key_0.bin'},
          mapUriMap: {'https://example.com/vod/init.mp4': 'out_init_0.mp4'},
        );
        expect(rewritten, contains('#EXT-X-MAP:URI="out_init_0.mp4"'));
        expect(
          rewritten,
          contains(
            '#EXT-X-KEY:METHOD=AES-128,URI="out_key_0.bin",IV=0x00000001',
          ),
        );
        expect(rewritten, isNot(contains('#EXT-X-BYTERANGE')));
        expect(rewritten, contains('out_seg_0.ts'));
        expect(rewritten, contains('out_seg_1.ts'));

        final reparsedLocal = M3u8Parser.parse(
          rewritten,
          Uri.file('/tmp/local/out.m3u8'),
        ) as M3u8MediaPlaylist;
        expect(reparsedLocal.segments, hasLength(2));
        expect(reparsedLocal.segments[0].uri.path, endsWith('out_seg_0.ts'));
      },
    );

    test('distinguishes live playlist without #EXT-X-ENDLIST', () {
      const liveContent = '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
chunk0.ts
''';
      final parsed = M3u8Parser.parse(
        liveContent,
        Uri.parse('https://example.com/live.m3u8'),
      ) as M3u8MediaPlaylist;
      expect(parsed.isVod, isFalse);
      expect(parsed.isEndList, isFalse);
    });
  });

  group('HlsLogicalTaskHandler end-to-end', () {
    late HttpServer server;
    late int port;
    late Directory tempRoot;
    late Map<String, String> baseDirs;
    late List<TaskStatusUpdate> statuses;
    late List<TaskProgressUpdate> progresses;
    late LogicalTaskCoordinator coordinator;
    late Set<String> failOnceSeen;
    late int activeHttpDownloads;
    late int peakHttpDownloads;
    late bool delaySegments;
    late bool rejectWithPause;
    final completersById = <String, Completer<TaskStatus>>{};
    final inFlightClients = <String, HttpClientRequest>{};

    setUp(() async {
      tempRoot = Directory.systemTemp.createTempSync('hls_unit_');
      baseDirs = {
        for (final bd in BaseDirectory.values)
          bd.index.toString(): Directory(p.join(tempRoot.path, bd.name)).path,
      };
      for (final d in baseDirs.values) {
        Directory(d).createSync(recursive: true);
      }
      statuses = [];
      progresses = [];
      failOnceSeen = {};
      activeHttpDownloads = 0;
      peakHttpDownloads = 0;
      delaySegments = false;
      rejectWithPause = false;
      completersById.clear();
      inFlightClients.clear();

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) async {
        final path = req.uri.path;
        final variant = req.uri.queryParameters['variant'] ?? 'high';
        if (path == '/master.m3u8') {
          final enc = req.uri.queryParameters['encrypted'] ?? 'false';
          final init = req.uri.queryParameters['init'] ?? 'false';
          final count = req.uri.queryParameters['count'] ?? '3';
          final failOnce = req.uri.queryParameters['failOnce'];
          final qHigh =
              'variant=high&encrypted=$enc&init=$init&count=$count'
              '${failOnce != null ? '&failOnce=$failOnce' : ''}';
          final qLow =
              'variant=low&encrypted=$enc&init=$init&count=$count'
              '${failOnce != null ? '&failOnce=$failOnce' : ''}';
          req.response
            ..statusCode = 200
            ..write(
              '#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=500000\n'
              'playlist.m3u8?$qLow\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=2000000\n'
              'playlist.m3u8?$qHigh\n',
            );
          await req.response.close();
          return;
        }
        if (path == '/playlist.m3u8') {
          final encrypted = req.uri.queryParameters['encrypted'] == 'true';
          final init = req.uri.queryParameters['init'] == 'true';
          final count = int.parse(req.uri.queryParameters['count'] ?? '3');
          final failOnce = req.uri.queryParameters['failOnce'];
          final buf = StringBuffer()
            ..writeln('#EXTM3U')
            ..writeln('#EXT-X-VERSION:7')
            ..writeln('#EXT-X-TARGETDURATION:4')
            ..writeln('#EXT-X-PLAYLIST-TYPE:VOD');
          if (encrypted) {
            buf.writeln('#EXT-X-KEY:METHOD=AES-128,URI="key.bin"');
          }
          if (init) {
            buf.writeln('#EXT-X-MAP:URI="init.mp4"');
          }
          for (var i = 0; i < count; i++) {
            buf.writeln('#EXTINF:${i + 1}.0,');
            final fq = (i == 0 && failOnce != null)
                ? '&failOnce=$failOnce'
                : '';
            buf.writeln('seg_$i.ts?variant=$variant$fq');
          }
          buf.writeln('#EXT-X-ENDLIST');
          req.response
            ..statusCode = 200
            ..write(buf.toString());
          await req.response.close();
          return;
        }
        if (path == '/live.m3u8') {
          req.response
            ..statusCode = 200
            ..write(
              '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:2.0,\nseg_0.ts\n',
            );
          await req.response.close();
          return;
        }
        if (path == '/key.bin') {
          req.response
            ..statusCode = 200
            ..add(List<int>.generate(16, (i) => i + 10));
          await req.response.close();
          return;
        }
        if (path == '/init.mp4') {
          req.response
            ..statusCode = 200
            ..add(utf8.encode('INIT-HEADER:'));
          await req.response.close();
          return;
        }
        if (path.startsWith('/seg_')) {
          final failKey = req.uri.queryParameters['failOnce'];
          if (failKey != null && failOnceSeen.add(failKey)) {
            req.response.statusCode = 500;
            await req.response.close();
            return;
          }
          activeHttpDownloads++;
          if (activeHttpDownloads > peakHttpDownloads) {
            peakHttpDownloads = activeHttpDownloads;
          }
          try {
            if (delaySegments) {
              await Future<void>.delayed(const Duration(milliseconds: 60));
            }
            req.response
              ..statusCode = 200
              ..add(utf8.encode('[$variant:$path]'));
            await req.response.close();
          } finally {
            activeHttpDownloads--;
          }
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      coordinator = LogicalTaskCoordinator(
        enqueueSubTask: (subTask, {resumeData}) async {
          final dest = File(
            p.join(
              baseDirs[subTask.baseDirectory.index.toString()]!,
              subTask.directory,
              subTask.filename,
            ),
          );
          await dest.parent.create(recursive: true);
          unawaited(() async {
            final client = HttpClient();
            try {
              final request = await client.getUrl(Uri.parse(subTask.url));
              inFlightClients[subTask.taskId] = request;
              final response = await request.close();
              if (response.statusCode == 200) {
                await response.pipe(dest.openWrite());
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(subTask, TaskStatus.complete),
                );
              } else {
                await response.drain<void>();
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(
                    subTask,
                    TaskStatus.failed,
                    TaskHttpException(
                      'HTTP ${response.statusCode}',
                      response.statusCode,
                    ),
                  ),
                );
              }
            } catch (e) {
              if (rejectWithPause) {
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(subTask, TaskStatus.paused),
                );
              }
            } finally {
              inFlightClients.remove(subTask.taskId);
              client.close(force: true);
            }
          }());
          return true;
        },
        pauseSubTask: (subTask) async {
          rejectWithPause = true;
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
            completersById[u.task.taskId]?.complete(u.status);
          }
        },
        emitProgressUpdate: progresses.add,
        emitCanResume: (_, _) {},
        baseDirectoriesProvider: () async => baseDirs,
        retryDelayCalculator: (_, _) => const Duration(milliseconds: 10),
      );
      coordinator.registerHandler(hlsProtocol, hlsLogicalTaskHandlerFactory);
    });

    tearDown(() async {
      coordinator.clear();
      await server.close(force: true);
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<TaskStatus> runHlsTask(HlsDownloadTask task) async {
      final completer = Completer<TaskStatus>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);
      return completer.future.timeout(const Duration(seconds: 10));
    }

    test('downloads master playlist (localPlaylist mode with key + init)', () async {
      final task = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/master.m3u8?encrypted=true&init=true&count=3',
        filename: 'movie.m3u8',
        directory: 'hls_out',
      );
      final status = await runHlsTask(task);
      expect(status, TaskStatus.complete);

      final outDir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'hls_out',
      );
      final manifestFile = File(p.join(outDir, 'movie.m3u8'));
      expect(await manifestFile.exists(), isTrue);
      final parsed = M3u8Parser.parse(
        await manifestFile.readAsString(),
        manifestFile.uri,
      ) as M3u8MediaPlaylist;
      expect(parsed.segments, hasLength(3));
      for (var i = 0; i < 3; i++) {
        final segFile = File.fromUri(parsed.segments[i].uri);
        expect(await segFile.exists(), isTrue);
        expect(await segFile.readAsString(), '[high:/seg_$i.ts]');
      }
      final keyFile = File.fromUri(parsed.segments.first.key!.uri!);
      expect(
        await keyFile.readAsBytes(),
        List<int>.generate(16, (i) => i + 10),
      );
      final initFile = File.fromUri(parsed.segments.first.initMap!.uri);
      expect(await initFile.readAsString(), 'INIT-HEADER:');
    });

    test('stitchSegments concatenates init and segments with lowestBandwidth variant', () async {
      final task = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/master.m3u8?init=true&count=3',
        filename: 'stitched.ts',
        variantSelection: HlsVariantSelection.lowestBandwidth,
        outputMode: HlsOutputMode.stitchSegments,
      );
      final status = await runHlsTask(task);
      expect(status, TaskStatus.complete);

      final stitchedFile = File(
        p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'stitched.ts',
        ),
      );
      expect(
        await stitchedFile.readAsString(),
        'INIT-HEADER:[low:/seg_0.ts][low:/seg_1.ts][low:/seg_2.ts]',
      );
    });

    test(
      'rejects live playlist and encrypted stitchSegments cleanly',
      () async {
        final liveTask = HlsDownloadTask.create(
          url: 'http://127.0.0.1:$port/live.m3u8',
          filename: 'live.m3u8',
        );
        expect(await runHlsTask(liveTask), TaskStatus.failed);
        expect(
          statuses.last.exception?.description,
          contains('Live HLS playlists'),
        );

        final encStitchTask = HlsDownloadTask.create(
          url: 'http://127.0.0.1:$port/master.m3u8?encrypted=true',
          filename: 'enc.ts',
          outputMode: HlsOutputMode.stitchSegments,
        );
        expect(await runHlsTask(encStitchTask), TaskStatus.failed);
        expect(
          statuses.last.exception?.description,
          contains('Encrypted HLS streams cannot be concatenated'),
        );
      },
    );

    test(
      'enforces sliding-window concurrency and auto-retries failed segments',
      () async {
        delaySegments = true;
        final task = HlsDownloadTask.create(
          url: 'http://127.0.0.1:$port/master.m3u8?count=6&failOnce=segRetry',
          filename: 'window.ts',
          maxConcurrentSegments: 2,
          subTaskRetries: 2,
          outputMode: HlsOutputMode.stitchSegments,
        );
        final status = await runHlsTask(task);
        expect(status, TaskStatus.complete);
        expect(peakHttpDownloads, lessThanOrEqualTo(2));
      },
    );

    test('pause, resume, and cancel work cleanly', () async {
      delaySegments = true;
      final pauseTask = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/master.m3u8?count=4',
        filename: 'paused.ts',
        maxConcurrentSegments: 1,
        outputMode: HlsOutputMode.stitchSegments,
      );
      final doneCompleter = Completer<TaskStatus>();
      completersById[pauseTask.taskId] = doneCompleter;
      await coordinator.enqueue(pauseTask);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await coordinator.pause(pauseTask.taskId), isTrue);
      expect(statuses.last.status, TaskStatus.paused);

      rejectWithPause = false;
      expect(await coordinator.resume(pauseTask), isTrue);
      expect(
        await doneCompleter.future.timeout(const Duration(seconds: 10)),
        TaskStatus.complete,
      );

      final cancelTask = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/master.m3u8?count=6',
        filename: 'canceled.ts',
        maxConcurrentSegments: 1,
        outputMode: HlsOutputMode.stitchSegments,
      );
      final cancelCompleter = Completer<TaskStatus>();
      completersById[cancelTask.taskId] = cancelCompleter;
      await coordinator.enqueue(cancelTask);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(await coordinator.cancel(cancelTask.taskId), isTrue);
      expect(
        await cancelCompleter.future.timeout(const Duration(seconds: 5)),
        TaskStatus.canceled,
      );
      expect(coordinator.allTasks(), isEmpty);
    });
  });
}
