// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/dash.dart';
import 'package:background_downloader/hls.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'test_utils.dart';

const _twoPhaseProtocol = 'test_two_phase';

@pragma('vm:entry-point')
LogicalTaskHandler _twoPhaseTestHandlerFactory() => _TwoPhaseTestHandler();

final class _TwoPhaseTestHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onEnqueue(LogicalTaskContext context) async {
    final data = context.task.protocolData;
    final url1 = data['url1'] as String;
    final subTaskRetries = (data['subTaskRetries'] as num?)?.toInt() ?? 0;
    context.state['phase'] = 1;
    final part1 = DownloadTask(
      taskId: '${context.task.taskId}_part1',
      url: url1,
      filename: 'part1.bin',
      directory: context.workingDirectoryRelativePath,
      baseDirectory: BaseDirectory.applicationSupport,
      updates: Updates.statusAndProgress,
      retries: subTaskRetries,
      priority: context.task.priority,
    );
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(part1, progressWeight: 0.5)],
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async {
    if (update.status != TaskStatus.complete) {
      return LogicalTaskResponse.fail(
        context.task,
        update.exception ??
            TaskException('Sub-task failed with ${update.status.name}'),
      );
    }
    final phase = (context.state['phase'] as num?)?.toInt() ?? 1;
    if (phase == 1) {
      final part1File = File(
        p.join(context.workingDirectory.path, 'part1.bin'),
      );
      if (!await part1File.exists()) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskException('part1.bin missing in working directory'),
        );
      }
      final data = context.task.protocolData;
      final url2 = data['url2'] as String;
      final subTaskRetries = (data['subTaskRetries'] as num?)?.toInt() ?? 0;
      context.state['phase'] = 2;
      final part2 = DownloadTask(
        taskId: '${context.task.taskId}_part2',
        url: url2,
        filename: 'part2.bin',
        directory: context.workingDirectoryRelativePath,
        baseDirectory: BaseDirectory.applicationSupport,
        updates: Updates.statusAndProgress,
        retries: subTaskRetries,
        priority: context.task.priority,
      );
      return LogicalTaskResponse(
        tasksToEnqueue: [LogicalSubTaskRequest(part2, progressWeight: 0.5)],
      );
    }

    final part1File = File(p.join(context.workingDirectory.path, 'part1.bin'));
    final part2File = File(p.join(context.workingDirectory.path, 'part2.bin'));
    final outFile = File(context.filePath(context.task));
    await outFile.parent.create(recursive: true);
    final sink = outFile.openWrite();
    await sink.addStream(part1File.openRead());
    await sink.addStream(part2File.openRead());
    await sink.flush();
    await sink.close();
    return const LogicalTaskResponse(
      status: TaskStatus.complete,
      progress: 1.0,
    );
  }
}

void main() {
  late StreamSubscription<TaskUpdate> updatesSubscription;
  late StreamController<TaskUpdate> broadcastUpdates;
  final statusEvents = <TaskStatusUpdate>[];
  final progressEvents = <TaskProgressUpdate>[];
  final createdFiles = <String>[];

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
    Duration timeout = const Duration(seconds: 45),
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
    await FileDownloader().registerLogicalTaskHandler(
      protocol: _twoPhaseProtocol,
      factory: _twoPhaseTestHandlerFactory,
    );
    await registerHlsLogicalTaskHandler();
    await registerDashLogicalTaskHandler();
    await http.post(Uri.parse('http://$localServerHostPort/hls/reset'));
    await http.post(Uri.parse('http://$localServerHostPort/dash/reset'));
  });

  tearDown(() async {
    await updatesSubscription.cancel();
    await broadcastUpdates.close();
    await FileDownloader().unregisterLogicalTaskHandler(_twoPhaseProtocol);
    await FileDownloader().unregisterLogicalTaskHandler(hlsProtocol);
    await FileDownloader().unregisterLogicalTaskHandler(dashProtocol);
    await deleteTrackedArtifacts();
  });

  testWidgets('unregistered LogicalTask protocol returns false on enqueue', (
    tester,
  ) async {
    final task = LogicalTask(
      protocol: 'unregistered_protocol_xyz',
      filename: 'never_created.bin',
    );
    final ok = await FileDownloader().enqueue(task);
    expect(ok, isFalse);
  });

  testWidgets(
    'custom two-phase LogicalTask orchestrates sub-tasks, weighted progress, allTasks, and scratch cleanup',
    (tester) async {
      final task = LogicalTask(
        protocol: _twoPhaseProtocol,
        protocolData: {
          'url1':
              'http://$localServerHostPort/hls/segment_0.ts?variant=custom&delay=0.4&size=8192',
          'url2':
              'http://$localServerHostPort/hls/segment_1.ts?variant=custom&delay=0.4&size=8192',
        },
        filename: 'two_phase_out.bin',
        updates: Updates.statusAndProgress,
      );
      final docsDir = await getApplicationDocumentsDirectory();
      final outPath = p.join(docsDir.path, 'two_phase_out.bin');
      createdFiles.add(outPath);

      final enqueued = await FileDownloader().enqueue(task);
      expect(enqueued, isTrue);

      await waitForStatus(task.taskId, TaskStatus.running);
      final activeTasks = await FileDownloader().allTasks();
      expect(activeTasks.any((t) => t.taskId == task.taskId), isTrue);
      expect(
        activeTasks.any((t) => t.options?.subTaskOptions != null),
        isFalse,
      );

      final finalUpdate = await waitForFinalStatus(task.taskId);
      expect(finalUpdate.status, equals(TaskStatus.complete));

      final outFile = File(outPath);
      expect(await outFile.exists(), isTrue);
      final bytes = await outFile.readAsBytes();
      expect(bytes.length, equals(16384));
      final head1 = String.fromCharCodes(bytes.sublist(0, 16));
      final head2 = String.fromCharCodes(bytes.sublist(8192, 8208));
      expect(head1, startsWith('SEG-0000-custom:'));
      expect(head2, startsWith('SEG-0001-custom:'));

      final statuses = statusEvents
          .where((e) => e.task.taskId == task.taskId)
          .map((e) => e.status)
          .toList();
      expect(
        statuses,
        containsAllInOrder([
          TaskStatus.enqueued,
          TaskStatus.running,
          TaskStatus.complete,
        ]),
      );

      final progressVals = progressEvents
          .where((e) => e.task.taskId == task.taskId)
          .map((e) => e.progress)
          .toList();
      expect(progressVals.any((p) => p > 0.0 && p < 1.0), isTrue);
      expect(progressVals.last, equals(1.0));

      final appSupportDir = await getApplicationSupportDirectory();
      final logicalTasksRoot = Directory(
        p.join(appSupportDir.path, 'background_downloader', 'logical_tasks'),
      );
      if (await logicalTasksRoot.exists()) {
        final entries = await logicalTasksRoot.list().toList();
        expect(
          entries.any((e) => p.basename(e.path).contains(task.taskId)),
          isFalse,
        );
      }
    },
  );

  testWidgets('native auto-retry succeeds for transient sub-task failure', (
    tester,
  ) async {
    final task = LogicalTask(
      protocol: _twoPhaseProtocol,
      protocolData: {
        'url1':
            'http://$localServerHostPort/hls/segment_0.ts?fail_once=it_retry_key&size=2048',
        'url2': 'http://$localServerHostPort/hls/segment_1.ts?size=2048',
        'subTaskRetries': 2,
      },
      filename: 'two_phase_retry.bin',
    );
    final docsDir = await getApplicationDocumentsDirectory();
    final outPath = p.join(docsDir.path, 'two_phase_retry.bin');
    createdFiles.add(outPath);

    expect(await FileDownloader().enqueue(task), isTrue);
    final finalUpdate = await waitForFinalStatus(
      task.taskId,
      timeout: const Duration(seconds: 60),
    );
    expect(finalUpdate.status, equals(TaskStatus.complete));
    expect(await File(outPath).length(), equals(4096));
  });

  testWidgets(
    'HLS localPlaylist downloads master variant, key, init map, and rewrites manifest',
    (tester) async {
      final docsDir = await getApplicationDocumentsDirectory();
      const targetSubdir = 'hls_local_test';
      final hlsTask = HlsDownloadTask.create(
        url:
            'http://$localServerHostPort/hls/master.m3u8?segments=4&encrypted=true&init_map=true&size=4096',
        filename: 'stream.m3u8',
        directory: targetSubdir,
        outputMode: HlsOutputMode.localPlaylist,
        maxConcurrentSegments: 2,
      );
      final destDir = Directory(p.join(docsDir.path, targetSubdir));

      expect(await FileDownloader().enqueue(hlsTask), isTrue);
      final finalUpdate = await waitForFinalStatus(
        hlsTask.taskId,
        timeout: const Duration(seconds: 60),
      );
      expect(finalUpdate.status, equals(TaskStatus.complete));

      final manifestFile = File(p.join(destDir.path, 'stream.m3u8'));
      expect(await manifestFile.exists(), isTrue);
      final manifestContent = await manifestFile.readAsString();
      final parsed = M3u8Parser.parse(manifestContent, manifestFile.uri);
      expect(parsed, isA<M3u8MediaPlaylist>());
      final media = parsed as M3u8MediaPlaylist;
      expect(media.segments.length, equals(4));
      for (final seg in media.segments) {
        final segFile = File.fromUri(seg.uri);
        expect(await segFile.exists(), isTrue);
        expect(await segFile.length(), equals(4096));
        final head = String.fromCharCodes(
          (await segFile.readAsBytes()).take(14),
        );
        expect(head, contains('-high:'));
        if (seg.key?.uri != null) {
          expect(await File.fromUri(seg.key!.uri!).exists(), isTrue);
        }
        if (seg.initMap?.uri != null) {
          final initBytes = await File.fromUri(seg.initMap!.uri).readAsBytes();
          expect(String.fromCharCodes(initBytes), equals('FTYP-INIT-HEADER'));
        }
      }

      if (await destDir.exists()) {
        await destDir.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'HLS stitchSegments with lowestBandwidth concatenates init and low-variant segments',
    (tester) async {
      final docsDir = await getApplicationDocumentsDirectory();
      final outPath = p.join(docsDir.path, 'stitched.mp4');
      createdFiles.add(outPath);

      final hlsTask = HlsDownloadTask.create(
        url:
            'http://$localServerHostPort/hls/master.m3u8?segments=3&init_map=true&size=2048',
        filename: 'stitched.mp4',
        variantSelection: HlsVariantSelection.lowestBandwidth,
        outputMode: HlsOutputMode.stitchSegments,
        maxConcurrentSegments: 2,
      );

      expect(await FileDownloader().enqueue(hlsTask), isTrue);
      final finalUpdate = await waitForFinalStatus(hlsTask.taskId);
      expect(finalUpdate.status, equals(TaskStatus.complete));

      final bytes = await File(outPath).readAsBytes();
      const initHeader = 'FTYP-INIT-HEADER';
      expect(bytes.length, equals(initHeader.length + 3 * 2048));
      expect(
        String.fromCharCodes(bytes.sublist(0, initHeader.length)),
        equals(initHeader),
      );
      expect(
        String.fromCharCodes(
          bytes.sublist(initHeader.length, initHeader.length + 13),
        ),
        equals('SEG-0000-low:'),
      );
      expect(
        String.fromCharCodes(
          bytes.sublist(
            initHeader.length + 2 * 2048,
            initHeader.length + 2 * 2048 + 13,
          ),
        ),
        equals('SEG-0002-low:'),
      );
    },
  );

  testWidgets('HLS rejects live playlist without #EXT-X-ENDLIST', (
    tester,
  ) async {
    final hlsTask = HlsDownloadTask.create(
      url: 'http://$localServerHostPort/hls/playlist.m3u8?live=true',
      filename: 'live_should_fail.m3u8',
    );
    expect(await FileDownloader().enqueue(hlsTask), isTrue);
    final finalUpdate = await waitForFinalStatus(hlsTask.taskId);
    expect(finalUpdate.status, equals(TaskStatus.failed));
  });

  testWidgets('HLS pause and resume completes cleanly', (tester) async {
    final docsDir = await getApplicationDocumentsDirectory();
    final outPath = p.join(docsDir.path, 'hls_paused_resume.mp4');
    createdFiles.add(outPath);

    final hlsTask = HlsDownloadTask.create(
      url:
          'http://$localServerHostPort/hls/playlist.m3u8?segments=4&delay=0.8&size=2048',
      filename: 'hls_paused_resume.mp4',
      maxConcurrentSegments: 1,
      outputMode: HlsOutputMode.stitchSegments,
      allowPause: true,
    );

    expect(await FileDownloader().enqueue(hlsTask), isTrue);
    await waitForStatus(hlsTask.taskId, TaskStatus.running);
    await Future<void>.delayed(const Duration(milliseconds: 500));

    final paused = await FileDownloader().pause(hlsTask);
    expect(paused, isTrue);
    await waitForStatus(hlsTask.taskId, TaskStatus.paused);

    final resumed = await FileDownloader().resume(hlsTask);
    expect(resumed, isTrue);

    final finalUpdate = await waitForFinalStatus(
      hlsTask.taskId,
      timeout: const Duration(seconds: 60),
    );
    expect(finalUpdate.status, equals(TaskStatus.complete));
    expect(await File(outPath).length(), equals(4 * 2048));
  });

  testWidgets('HLS cancel terminates active sub-tasks cleanly', (tester) async {
    final hlsTask = HlsDownloadTask.create(
      url:
          'http://$localServerHostPort/hls/playlist.m3u8?segments=6&delay=1.0&size=2048',
      filename: 'hls_canceled.mp4',
      maxConcurrentSegments: 2,
      outputMode: HlsOutputMode.stitchSegments,
    );

    expect(await FileDownloader().enqueue(hlsTask), isTrue);
    await waitForStatus(hlsTask.taskId, TaskStatus.running);
    await Future<void>.delayed(const Duration(milliseconds: 400));

    final canceled = await FileDownloader().cancelTaskWithId(hlsTask.taskId);
    expect(canceled, isTrue);
    final finalUpdate = await waitForFinalStatus(hlsTask.taskId);
    expect(finalUpdate.status, equals(TaskStatus.canceled));
    expect(await FileDownloader().allTasks(), isEmpty);
  });

  testWidgets(
    'DASH localManifest downloads video + audio tracks with transient retry',
    (tester) async {
      final docsDir = await getApplicationDocumentsDirectory();
      const targetSubdir = 'dash_local_test';
      final dashTask = DashDownloadTask.create(
        url:
            'http://$localServerHostPort/dash/manifest.mpd?mode=timeline&segments=3&size=4096&fail_once=dash_retry',
        filename: 'movie.mpd',
        directory: targetSubdir,
        trackSelection: DashTrackSelection.videoAndAudio,
        preferredAudioLanguage: 'es',
        maxConcurrentSegments: 2,
        subTaskRetries: 2,
        outputMode: DashOutputMode.localManifest,
      );
      final destDir = Directory(p.join(docsDir.path, targetSubdir));

      expect(await FileDownloader().enqueue(dashTask), isTrue);
      final finalUpdate = await waitForFinalStatus(
        dashTask.taskId,
        timeout: const Duration(seconds: 60),
      );
      expect(finalUpdate.status, equals(TaskStatus.complete));

      final manifestFile = File(p.join(destDir.path, 'movie.mpd'));
      expect(await manifestFile.exists(), isTrue);
      final parsed = MpdParser.parse(
        await manifestFile.readAsString(),
        manifestFile.uri,
      );
      final tracks = MpdParser.selectTracks(parsed);
      expect(tracks.length, equals(2));
      expect(tracks[0].representation.id, equals('v_high'));
      expect(tracks[1].representation.id, equals('a_es'));

      for (final track in tracks) {
        final initFile = File.fromUri(track.representation.initialization!.uri);
        expect(await initFile.exists(), isTrue);
        expect(
          await initFile.readAsString(),
          equals('DASH-INIT-${track.representation.id}:'),
        );
        expect(track.representation.segments.length, equals(3));
        for (var i = 0; i < track.representation.segments.length; i++) {
          final segFile = File.fromUri(track.representation.segments[i].uri);
          expect(await segFile.exists(), isTrue);
          expect(await segFile.length(), equals(4096));
          final expectedPrefix = 'DASH-SEG-${track.representation.id}-000$i:';
          final head = String.fromCharCodes(
            (await segFile.readAsBytes()).take(expectedPrefix.length),
          );
          expect(head, equals(expectedPrefix));
        }
      }

      if (await destDir.exists()) {
        await destDir.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'DASH stitchSegments with videoOnly and lowestBandwidth concatenates init and segments',
    (tester) async {
      final docsDir = await getApplicationDocumentsDirectory();
      final outPath = p.join(docsDir.path, 'dash_stitched.mp4');
      createdFiles.add(outPath);

      final dashTask = DashDownloadTask.create(
        url:
            'http://$localServerHostPort/dash/manifest.mpd?mode=list&segments=3&size=2048',
        filename: 'dash_stitched.mp4',
        trackSelection: DashTrackSelection.videoOnly,
        representationSelection: DashRepresentationSelection.lowestBandwidth,
        outputMode: DashOutputMode.stitchSegments,
        maxConcurrentSegments: 2,
      );

      expect(await FileDownloader().enqueue(dashTask), isTrue);
      final finalUpdate = await waitForFinalStatus(dashTask.taskId);
      expect(finalUpdate.status, equals(TaskStatus.complete));

      final bytes = await File(outPath).readAsBytes();
      const initHeader = 'DASH-INIT-v_low:';
      expect(bytes.length, equals(initHeader.length + 3 * 2048));
      expect(
        String.fromCharCodes(bytes.sublist(0, initHeader.length)),
        equals(initHeader),
      );
      expect(
        String.fromCharCodes(
          bytes.sublist(initHeader.length, initHeader.length + 20),
        ),
        equals('DASH-SEG-v_low-0000:'),
      );
      expect(
        String.fromCharCodes(
          bytes.sublist(
            initHeader.length + 2 * 2048,
            initHeader.length + 2 * 2048 + 20,
          ),
        ),
        equals('DASH-SEG-v_low-0002:'),
      );
    },
  );

  testWidgets('DASH rejects dynamic live manifest', (tester) async {
    final dashTask = DashDownloadTask.create(
      url: 'http://$localServerHostPort/dash/manifest.mpd?dynamic=true',
      filename: 'live_should_fail.mpd',
    );
    expect(await FileDownloader().enqueue(dashTask), isTrue);
    final finalUpdate = await waitForFinalStatus(dashTask.taskId);
    expect(finalUpdate.status, equals(TaskStatus.failed));
  });

  testWidgets('DASH pause, resume, and cancel complete cleanly', (
    tester,
  ) async {
    final docsDir = await getApplicationDocumentsDirectory();
    final outPath = p.join(docsDir.path, 'dash_paused_resume.mp4');
    createdFiles.add(outPath);

    final dashTask = DashDownloadTask.create(
      url:
          'http://$localServerHostPort/dash/manifest.mpd?segments=4&audio=false&delay=0.8&size=2048',
      filename: 'dash_paused_resume.mp4',
      trackSelection: DashTrackSelection.videoOnly,
      maxConcurrentSegments: 1,
      outputMode: DashOutputMode.stitchSegments,
      allowPause: true,
    );

    expect(await FileDownloader().enqueue(dashTask), isTrue);
    await waitForStatus(dashTask.taskId, TaskStatus.running);
    await Future<void>.delayed(const Duration(milliseconds: 500));

    final paused = await FileDownloader().pause(dashTask);
    expect(paused, isTrue);
    await waitForStatus(dashTask.taskId, TaskStatus.paused);

    final resumed = await FileDownloader().resume(dashTask);
    expect(resumed, isTrue);

    final finalUpdate = await waitForFinalStatus(
      dashTask.taskId,
      timeout: const Duration(seconds: 60),
    );
    expect(finalUpdate.status, equals(TaskStatus.complete));
    expect(
      await File(outPath).length(),
      equals('DASH-INIT-v_high:'.length + 4 * 2048),
    );

    final cancelTask = DashDownloadTask.create(
      url:
          'http://$localServerHostPort/dash/manifest.mpd?segments=6&audio=false&delay=1.0&size=2048',
      filename: 'dash_canceled.mp4',
      trackSelection: DashTrackSelection.videoOnly,
      maxConcurrentSegments: 2,
      outputMode: DashOutputMode.stitchSegments,
    );

    expect(await FileDownloader().enqueue(cancelTask), isTrue);
    await waitForStatus(cancelTask.taskId, TaskStatus.running);
    await Future<void>.delayed(const Duration(milliseconds: 400));

    final canceled = await FileDownloader().cancelTaskWithId(cancelTask.taskId);
    expect(canceled, isTrue);
    final cancelFinal = await waitForFinalStatus(cancelTask.taskId);
    expect(cancelFinal.status, equals(TaskStatus.canceled));
    expect(await FileDownloader().allTasks(), isEmpty);
  });
}
