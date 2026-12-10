import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/dash.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('MpdParser', () {
    test('parses ISO 8601 durations and formats cleanly', () {
      expect(MpdParser.parseDuration('PT10S'), 10.0);
      expect(MpdParser.parseDuration('PT1M30.5S'), 90.5);
      expect(MpdParser.parseDuration('P1DT1H2M3S'), 86400 + 3600 + 120 + 3);
      expect(MpdParser.formatDuration(10.0), 'PT10S');
      expect(MpdParser.formatDuration(12.5), 'PT12.5S');
      expect(
        () => MpdParser.parseDuration('invalid'),
        throwsA(isA<FormatException>()),
      );
    });

    test('parses SegmentTemplate with fixed duration, tokens, entities, and hierarchical BaseURL', () {
      const xml = '''
\uFEFF<?xml version="1.0" encoding="UTF-8"?>
<!-- Sample MPD -->
<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT5.5S">
  <BaseURL>https://cdn.example/root/</BaseURL>
  <Period id="p0">
    <BaseURL>vod/</BaseURL>
    <AdaptationSet id="0" contentType="video" mimeType="video/mp4" codecs="avc1.4d401f">
      <SegmentTemplate timescale="1000" duration="2000" startNumber="1" initialization="init_\$RepresentationID\$.mp4" media="seg_\$RepresentationID\$_\$Bandwidth\$_\$Number%04d\$.m4s?q=1&amp;x=\$\$"/>
      <Representation id="v_low" bandwidth="500000" width="640" height="360"/>
      <Representation id="v_high" bandwidth="2000000" width="1280" height="720"/>
    </AdaptationSet>
    <AdaptationSet id="1" contentType="audio" mimeType="audio/mp4" lang="en-US">
      <Representation id="a_en" bandwidth="128000" audioSamplingRate="48000">
        <SegmentTemplate timescale="1000" duration="2000" startNumber="1" initialization="a_init.mp4" media="a_\$Number\$.m4s"/>
      </Representation>
    </AdaptationSet>
    <AdaptationSet id="2" contentType="audio" mimeType="audio/mp4" lang="es">
      <Representation id="a_es" bandwidth="96000" audioSamplingRate="48000">
        <SegmentTemplate timescale="1000" duration="2000" startNumber="1" initialization="a_es_init.mp4" media="a_es_\$Number\$.m4s"/>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
''';
      final manifest = MpdParser.parse(
        xml,
        Uri.parse('https://origin.example/manifest.mpd'),
      );
      expect(manifest.isStatic, isTrue);
      expect(manifest.isDynamic, isFalse);
      expect(manifest.mediaPresentationDurationSeconds, 5.5);

      final tracks = MpdParser.selectTracks(
        manifest,
        representationSelection: DashRepresentationSelection.closestBandwidth,
        targetBandwidth: 700000,
        preferredAudioLanguage: 'es',
      );
      expect(tracks, hasLength(2));
      expect(tracks[0].trackRole, 'video');
      expect(tracks[0].representation.id, 'v_low');
      expect(
        tracks[0].representation.initialization?.uri,
        Uri.parse('https://cdn.example/root/vod/init_v_low.mp4'),
      );
      expect(tracks[0].representation.segments, hasLength(3));
      expect(
        tracks[0].representation.segments[0].uri,
        Uri.parse(
          'https://cdn.example/root/vod/seg_v_low_500000_0001.m4s?q=1&x=\$',
        ),
      );
      expect(
        tracks[0].representation.segments[2].duration,
        closeTo(1.5, 0.001),
      );

      expect(tracks[1].trackRole, 'audio');
      expect(tracks[1].representation.id, 'a_es');
    });

    test('parses SegmentTimeline including repeats and r="-1"', () {
      const xml = '''
<MPD type="static" mediaPresentationDuration="PT10S">
  <Period>
    <AdaptationSet contentType="video" mimeType="video/mp4">
      <Representation id="v1" bandwidth="1500000">
        <SegmentTemplate timescale="1000" startNumber="0" media="seg_\$Time\$.m4s">
          <SegmentTimeline>
            <S t="0" d="2000" r="1"/>
            <S d="3000" r="-1"/>
          </SegmentTimeline>
        </SegmentTemplate>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
''';
      final manifest = MpdParser.parse(
        xml,
        Uri.parse('https://example.com/dash/manifest.mpd'),
      );
      final rep =
          manifest.periods.first.adaptationSets.first.representations.first;
      expect(rep.segments, hasLength(4));
      expect(rep.segments.map((s) => s.time), [0, 2000, 4000, 7000]);
      expect(rep.segments.map((s) => s.duration), [2.0, 2.0, 3.0, 3.0]);
      expect(
        rep.segments.last.uri,
        Uri.parse('https://example.com/dash/seg_7000.m4s'),
      );
    });

    test('parses SegmentList with Initialization, byte ranges, and ContentProtection', () {
      const xml = '''
<MPD type="static" mediaPresentationDuration="PT4S">
  <Period>
    <AdaptationSet contentType="video" mimeType="video/mp4">
      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc" cenc:default_KID="00112233-4455-6677-8899-aabbccddeeff"/>
      <Representation id="v_range" bandwidth="1000000">
        <BaseURL>packed.mp4</BaseURL>
        <SegmentList timescale="1000" duration="2000">
          <Initialization range="0-99"/>
          <SegmentURL mediaRange="100-599"/>
          <SegmentURL mediaRange="600-1099"/>
        </SegmentList>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
''';
      final manifest = MpdParser.parse(
        xml,
        Uri.parse('https://example.com/manifest.mpd'),
      );
      final set = manifest.periods.first.adaptationSets.first;
      expect(set.isEncrypted, isTrue);
      final rep = set.representations.first;
      expect(rep.isEncrypted, isTrue);
      expect(
        rep.contentProtections.first.defaultKid,
        '00112233-4455-6677-8899-aabbccddeeff',
      );
      expect(rep.initialization?.byteRange?.rangeHeader, 'bytes=0-99');
      expect(rep.segments, hasLength(2));
      expect(rep.segments[0].byteRange?.rangeHeader, 'bytes=100-599');
      expect(rep.segments[1].byteRange?.rangeHeader, 'bytes=600-1099');
    });

    test('parses single-file SegmentBase representation and round-trips buildLocalManifest', () {
      const xml = '''
<MPD type="static" mediaPresentationDuration="PT6S">
  <Period>
    <AdaptationSet contentType="video" mimeType="video/mp4">
      <Representation id="single" bandwidth="1200000" width="1280" height="720">
        <BaseURL>movie.mp4</BaseURL>
        <SegmentBase>
          <Initialization range="0-799"/>
        </SegmentBase>
      </Representation>
    </AdaptationSet>
  </Period>
</MPD>
''';
      final manifest = MpdParser.parse(
        xml,
        Uri.parse('https://example.com/vod/manifest.mpd'),
      );
      final tracks = MpdParser.selectTracks(manifest);
      expect(
        tracks.single.representation.initialization?.byteRange?.rangeHeader,
        'bytes=0-799',
      );
      expect(
        tracks.single.representation.segments.single.uri,
        Uri.parse('https://example.com/vod/movie.mp4'),
      );

      final localXml = MpdParser.buildLocalManifest(
        sourceManifest: manifest,
        selectedTracks: tracks,
        localInitFilenames: {tracks.single.key: 'local_init.mp4'},
        localSegmentFilenames: {
          tracks.single.key: ['local_seg_0.m4s'],
        },
      );
      final reparsed = MpdParser.parse(
        localXml,
        File('/tmp/local/manifest.mpd').uri,
      );
      final localRep =
          reparsed.periods.first.adaptationSets.first.representations.first;
      expect(
        localRep.initialization?.uri,
        File('/tmp/local/local_init.mp4').uri,
      );
      expect(
        localRep.segments.single.uri,
        File('/tmp/local/local_seg_0.m4s').uri,
      );
    });
  });

  group('DashLogicalTaskHandler end-to-end', () {
    late Directory tempRoot;
    late Map<String, String> baseDirs;
    late HttpServer server;
    late int port;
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
      tempRoot = Directory.systemTemp.createTempSync('dash_unit_');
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
        if (path == '/manifest.mpd') {
          final mode = req.uri.queryParameters['mode'] ?? 'template';
          final count = int.parse(req.uri.queryParameters['count'] ?? '3');
          final encrypted = req.uri.queryParameters['encrypted'] == 'true';
          final dynamicType = req.uri.queryParameters['dynamic'] == 'true';
          final includeAudio = req.uri.queryParameters['audio'] != 'false';
          final failOnce = req.uri.queryParameters['failOnce'];
          final mpdType = dynamicType ? 'dynamic' : 'static';
          final prot = encrypted
              ? '<ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" value="cenc"/>'
              : '';

          String repMedia(String repId) {
            if (mode == 'list') {
              final initLen = 'INIT-$repId:'.length;
              final segLen = '[S0-$repId]'.length;
              final b = StringBuffer()
                ..writeln('<SegmentList timescale="1000" duration="2000">')
                ..writeln(
                  '<Initialization sourceURL="packed_$repId.mp4" range="0-${initLen - 1}"/>',
                );
              for (var i = 0; i < count; i++) {
                final start = initLen + i * segLen;
                final end = start + segLen - 1;
                b.writeln(
                  '<SegmentURL media="packed_$repId.mp4" mediaRange="$start-$end"/>',
                );
              }
              b.writeln('</SegmentList>');
              return b.toString();
            }
            final failParam = failOnce != null ? '?failOnce=$failOnce' : '';
            return '<SegmentTemplate timescale="1000" duration="2000" startNumber="0" '
                'initialization="init_\$RepresentationID\$.mp4" '
                'media="seg_\$RepresentationID\$_\$Number%04d\$.m4s$failParam"/>';
          }

          final audioXml = includeAudio
              ? '''
    <AdaptationSet id="1" contentType="audio" mimeType="audio/mp4" lang="en">
      <Representation id="a_en" bandwidth="128000">${repMedia('a_en')}</Representation>
    </AdaptationSet>
    <AdaptationSet id="2" contentType="audio" mimeType="audio/mp4" lang="es">
      <Representation id="a_es" bandwidth="128000">${repMedia('a_es')}</Representation>
    </AdaptationSet>'''
              : '';

          req.response
            ..statusCode = 200
            ..write('''
<MPD type="$mpdType" mediaPresentationDuration="PT${count * 2}S">
  <Period id="0" duration="PT${count * 2}S">
    <AdaptationSet id="0" contentType="video" mimeType="video/mp4">
      $prot
      <Representation id="v_low" bandwidth="500000" width="640" height="360">
        ${repMedia('v_low')}
      </Representation>
      <Representation id="v_high" bandwidth="2000000" width="1280" height="720">
        ${repMedia('v_high')}
      </Representation>
    </AdaptationSet>
    $audioXml
  </Period>
</MPD>
''');
          await req.response.close();
          return;
        }
        if (path.startsWith('/init_') && path.endsWith('.mp4')) {
          final track = path.substring('/init_'.length, path.length - 4);
          req.response
            ..statusCode = 200
            ..add(utf8.encode('INIT-$track:'));
          await req.response.close();
          return;
        }
        if (path.startsWith('/packed_') && path.endsWith('.mp4')) {
          final track = path.substring('/packed_'.length, path.length - 4);
          final full = utf8.encode(
            'INIT-$track:[S0-$track][S1-$track][S2-$track]',
          );
          final rangeHeader = req.headers.value('range');
          if (rangeHeader != null) {
            final match = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rangeHeader)!;
            final s = int.parse(match.group(1)!);
            final e = int.parse(match.group(2)!);
            req.response
              ..statusCode = 206
              ..add(full.sublist(s, e + 1));
          } else {
            req.response
              ..statusCode = 200
              ..add(full);
          }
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
              ..add(utf8.encode('[$path]'));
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
              subTask.headers.forEach(request.headers.set);
              inFlightClients[subTask.taskId] = request;
              final response = await request.close();
              if (response.statusCode == 200 || response.statusCode == 206) {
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
            } catch (_) {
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
      coordinator.registerHandler(dashProtocol, dashLogicalTaskHandlerFactory);
    });

    tearDown(() async {
      coordinator.clear();
      await server.close(force: true);
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<TaskStatus> runDashTask(DashDownloadTask task) async {
      final completer = Completer<TaskStatus>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);
      return completer.future.timeout(const Duration(seconds: 10));
    }

    test('downloads multi-track video+audio in localManifest mode with preferred language', () async {
      final task = DashDownloadTask.create(
        url: 'http://127.0.0.1:$port/manifest.mpd?count=3',
        filename: 'movie.mpd',
        directory: 'dash_out',
        preferredAudioLanguage: 'es',
      );
      expect(await runDashTask(task), TaskStatus.complete);

      final outDir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'dash_out',
      );
      final manifestFile = File(p.join(outDir, 'movie.mpd'));
      expect(await manifestFile.exists(), isTrue);

      final parsed = MpdParser.parse(
        await manifestFile.readAsString(),
        manifestFile.uri,
      );
      final tracks = MpdParser.selectTracks(parsed);
      expect(tracks, hasLength(2));
      expect(tracks[0].representation.id, 'v_high');
      expect(tracks[1].representation.id, 'a_es');

      for (final track in tracks) {
        final initFile = File.fromUri(track.representation.initialization!.uri);
        expect(
          await initFile.readAsString(),
          'INIT-${track.representation.id}:',
        );
        for (var i = 0; i < 3; i++) {
          final segFile = File.fromUri(track.representation.segments[i].uri);
          expect(
            await segFile.readAsString(),
            '[/seg_${track.representation.id}_000$i.m4s]',
          );
        }
      }
    });

    test('stitchSegments concatenates init and segments with videoOnly and lowestBandwidth', () async {
      final task = DashDownloadTask.create(
        url: 'http://127.0.0.1:$port/manifest.mpd?count=3',
        filename: 'stitched_video.mp4',
        trackSelection: DashTrackSelection.videoOnly,
        representationSelection: DashRepresentationSelection.lowestBandwidth,
        outputMode: DashOutputMode.stitchSegments,
      );
      expect(await runDashTask(task), TaskStatus.complete);

      final outFile = File(
        p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'stitched_video.mp4',
        ),
      );
      expect(
        await outFile.readAsString(),
        'INIT-v_low:[/seg_v_low_0000.m4s][/seg_v_low_0001.m4s][/seg_v_low_0002.m4s]',
      );
    });

    test(
      'supports SegmentList with HTTP Range requests in stitchSegments mode',
      () async {
        final task = DashDownloadTask.create(
          url: 'http://127.0.0.1:$port/manifest.mpd?mode=list&count=3',
          filename: 'ranged.mp4',
          trackSelection: DashTrackSelection.videoOnly,
          representationSelection: DashRepresentationSelection.lowestBandwidth,
          outputMode: DashOutputMode.stitchSegments,
        );
        expect(await runDashTask(task), TaskStatus.complete);

        final outFile = File(
          p.join(
            baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
            'ranged.mp4',
          ),
        );
        expect(
          await outFile.readAsString(),
          'INIT-v_low:[S0-v_low][S1-v_low][S2-v_low]',
        );
      },
    );

    test('rejects dynamic manifests, encrypted stitchSegments, and multi-track stitchSegments', () async {
      final dynTask = DashDownloadTask.create(
        url: 'http://127.0.0.1:$port/manifest.mpd?dynamic=true',
        filename: 'live.mpd',
      );
      expect(await runDashTask(dynTask), TaskStatus.failed);
      expect(
        statuses.last.exception?.description,
        contains('Dynamic live DASH'),
      );

      final encTask = DashDownloadTask.create(
        url: 'http://127.0.0.1:$port/manifest.mpd?encrypted=true',
        filename: 'enc.mp4',
        trackSelection: DashTrackSelection.videoOnly,
        outputMode: DashOutputMode.stitchSegments,
      );
      expect(await runDashTask(encTask), TaskStatus.failed);
      expect(
        statuses.last.exception?.description,
        contains('Encrypted DASH streams cannot be concatenated'),
      );

      final multiTrackStitch = DashDownloadTask.create(
        url: 'http://127.0.0.1:$port/manifest.mpd',
        filename: 'multi.mp4',
        trackSelection: DashTrackSelection.videoAndAudio,
        outputMode: DashOutputMode.stitchSegments,
      );
      expect(await runDashTask(multiTrackStitch), TaskStatus.failed);
      expect(
        statuses.last.exception?.description,
        contains('stitchSegments only supports a single track'),
      );
    });

    test('enforces sliding-window concurrency and auto-retries transient failures', () async {
      delaySegments = true;
      final task = DashDownloadTask.create(
        url:
            'http://127.0.0.1:$port/manifest.mpd?count=5&audio=false&failOnce=segRetry',
        filename: 'windowed.mp4',
        trackSelection: DashTrackSelection.videoOnly,
        maxConcurrentSegments: 2,
        subTaskRetries: 2,
        outputMode: DashOutputMode.stitchSegments,
      );
      expect(await runDashTask(task), TaskStatus.complete);
      expect(peakHttpDownloads, lessThanOrEqualTo(2));
    });

    test('pause, resume, and cancel work cleanly', () async {
      delaySegments = true;
      final pauseTask = DashDownloadTask.create(
        url: 'http://127.0.0.1:$port/manifest.mpd?count=4&audio=false',
        filename: 'paused.mp4',
        trackSelection: DashTrackSelection.videoOnly,
        maxConcurrentSegments: 1,
        outputMode: DashOutputMode.stitchSegments,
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

      final cancelTask = DashDownloadTask.create(
        url: 'http://127.0.0.1:$port/manifest.mpd?count=6&audio=false',
        filename: 'canceled.mp4',
        trackSelection: DashTrackSelection.videoOnly,
        maxConcurrentSegments: 1,
        outputMode: DashOutputMode.stitchSegments,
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
