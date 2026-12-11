import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:path/path.dart' as p;

import '../exceptions.dart';
import '../file_downloader.dart';
import '../logical_task/logical_task_context.dart';
import '../logical_task/logical_task_handler.dart';
import '../logical_task/logical_task_models.dart';
import '../models.dart';
import '../options/task_options.dart';
import '../task.dart';
import '../utils.dart';
import 'm3u8_parser.dart';

/// Protocol identifier for HLS (`.m3u8`) [LogicalTask]s.
const hlsProtocol = 'hls';

/// Output format produced by [HlsLogicalTaskHandler] upon completion.
enum HlsOutputMode {
  /// Saves local copies of all segments, encryption keys, and init sections
  /// alongside a rewritten local `.m3u8` playlist at the task's destination
  /// file path.
  localPlaylist,

  /// Concatenates the initialization section (if any) and all segments in
  /// playback order into a single file at the task's destination file path.
  ///
  /// Encrypted streams (`#EXT-X-KEY` with `METHOD != NONE`), streams with
  /// separate demuxed audio renditions, and subtitle renditions cannot be
  /// stitched without muxing/decryption and will fail cleanly.
  stitchSegments,
}

/// Top-level entrypoint factory for [HlsLogicalTaskHandler].
///
/// Annotated with `@pragma('vm:entry-point')` so Android/iOS headless background
/// engines can instantiate [HlsLogicalTaskHandler] after app kill.
@pragma('vm:entry-point')
LogicalTaskHandler hlsLogicalTaskHandlerFactory() => HlsLogicalTaskHandler();

/// Convenience helper to register [HlsLogicalTaskHandler] with
/// [FileDownloader].
Future<bool> registerHlsLogicalTaskHandler({bool registerPlugins = false}) =>
    FileDownloader().registerLogicalTaskHandler(
      protocol: hlsProtocol,
      factory: hlsLogicalTaskHandlerFactory,
      registerPlugins: registerPlugins,
    );

/// Convenience wrapper for constructing a [LogicalTask] targeting the
/// `hls` (`.m3u8`) protocol.
extension type const HlsDownloadTask(LogicalTask task) implements LogicalTask {
  /// Creates an HLS (`.m3u8`) [LogicalTask] configured with [url],
  /// [variantSelection], [preferredAudioLanguage], [subtitleSelection],
  /// [subtitleLanguages], [maxConcurrentSegments], and [outputMode].
  HlsDownloadTask.create({
    required String url,
    String? taskId,
    String? filename,
    Map<String, String>? headers,
    String directory = '',
    BaseDirectory baseDirectory = BaseDirectory.applicationDocuments,
    String group = FileDownloader.defaultGroup,
    Updates updates = Updates.statusAndProgress,
    bool requiresWiFi = false,
    int retries = 2,
    String metaData = '',
    String displayName = '',
    bool allowPause = true,
    int priority = 5,
    TaskOptions? options,
    TaskNotificationConfig? notificationConfig,
    Duration? stallTimeout,
    HlsVariantSelection variantSelection = HlsVariantSelection.highestBandwidth,
    int? targetBandwidth,
    String? preferredAudioLanguage,
    HlsSubtitleSelection? subtitleSelection,
    List<String>? subtitleLanguages,
    int maxConcurrentSegments = 4,
    HlsOutputMode outputMode = HlsOutputMode.localPlaylist,
    int subTaskRetries = 2,
    bool allowLivePlaylist = false,
  }) : task = LogicalTask(
         protocol: hlsProtocol,
         url: url,
         taskId: taskId,
         filename: filename ?? 'playlist.m3u8',
         headers: headers,
         directory: directory,
         baseDirectory: baseDirectory,
         group: group,
         updates: updates,
         requiresWiFi: requiresWiFi,
         retries: retries,
         metaData: metaData,
         displayName: displayName,
         allowPause: allowPause,
         priority: priority,
         options: options,
         notificationConfig: notificationConfig,
         stallTimeout: stallTimeout,
         protocolData: {
           'variantSelection': variantSelection.name,
           'targetBandwidth': ?targetBandwidth,
           'preferredAudioLanguage': ?preferredAudioLanguage,
           'subtitleSelection':
               (subtitleSelection ??
                       (subtitleLanguages != null &&
                               subtitleLanguages.isNotEmpty
                           ? HlsSubtitleSelection.selectedLanguages
                           : outputMode == HlsOutputMode.stitchSegments
                           ? HlsSubtitleSelection.none
                           : HlsSubtitleSelection.defaultOnly))
                   .name,
           'subtitleLanguages': ?subtitleLanguages,
           'maxConcurrentSegments': maxConcurrentSegments.clamp(1, 16),
           'outputMode': outputMode.name,
           'subTaskRetries': subTaskRetries,
           'allowLivePlaylist': allowLivePlaylist,
         },
       );
}

/// Pure-Dart [LogicalTaskHandler] that downloads VOD `.m3u8` HLS streams
/// (master or media playlists), including demuxed `#EXT-X-MEDIA` audio and
/// subtitle renditions, `#EXT-X-KEY`, `#EXT-X-MAP`, and `#EXT-X-BYTERANGE`
/// segments using weighted progress and a sliding concurrency window.
final class HlsLogicalTaskHandler extends LogicalTaskHandler {
  static const _phaseManifest = 'manifest';
  static const _phaseMediaPlaylists = 'mediaPlaylists';
  static const _phaseAssets = 'assets';
  static const _manifestWeight = 0.03;
  static const _mediaPlaylistsTotalWeight = 0.03;

  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final task = context.task;
    if (!isValidHttpUrl(task.url)) {
      return LogicalTaskResponse.fail(
        task,
        TaskUrlException('Invalid HLS playlist URL: "${task.url}"'),
      );
    }
    final manifestTask = _buildWorkDownloadTask(
      context: context,
      subIdSuffix: 'manifest',
      url: task.url,
      filename: 'initial.m3u8',
    );
    context.state
      ..['phase'] = _phaseManifest
      ..['manifestUrl'] = task.url
      ..['manifestLocalName'] = 'initial.m3u8'
      ..['manifestTaskId'] = manifestTask.taskId;

    return LogicalTaskResponse(
      tasksToEnqueue: [
        LogicalSubTaskRequest(manifestTask, progressWeight: _manifestWeight),
      ],
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async {
    final phase = context.state['phase'] as String?;
    return switch (update.status) {
      .complete => switch (phase) {
        _phaseManifest => _handleInitialManifestDownloaded(context),
        _phaseMediaPlaylists => _handleMediaPlaylistSubTaskComplete(
          context,
          update.task.taskId,
        ),
        _phaseAssets => _handleAssetDownloaded(context, update.task.taskId),
        _ => LogicalTaskResponse.fail(
          context.task,
          TaskException('Unexpected HLS phase "$phase"'),
        ),
      },
      .failed || .notFound || .canceled => _failFromSubTask(context, update),
      .paused ||
      .enqueued ||
      .running ||
      .waitingToRetry => const LogicalTaskResponse(),
    };
  }

  @override
  Future<LogicalTaskResponse> onPause(LogicalTaskContext context) async =>
      const LogicalTaskResponse(
        pauseAllSubTasks: true,
        status: TaskStatus.paused,
      );

  @override
  Future<LogicalTaskResponse> onResume(LogicalTaskContext context) async {
    final phase = context.state['phase'] as String?;
    if (phase == _phaseMediaPlaylists) {
      await _reconcileCompletedMediaPlaylistsOnDisk(context);
      if (_allMediaPlaylistsComplete(context)) {
        final next = await _handleAllMediaPlaylistsDownloaded(context);
        return next.status == null && next.statusUpdate == null
            ? LogicalTaskResponse(
                tasksToEnqueue: next.tasksToEnqueue,
                cancelAllSubTasks: next.cancelAllSubTasks,
                status: TaskStatus.running,
              )
            : next;
      }
      final toEnqueue = _fillMediaPlaylistWindow(context);
      return LogicalTaskResponse(
        resumeAllSubTasks: true,
        tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
        status: TaskStatus.running,
      );
    }
    if (phase == _phaseAssets) {
      await _reconcileCompletedFilesOnDisk(context);
      if (_allAssetsComplete(context)) {
        return _finalizeHlsOutput(context);
      }
      final toEnqueue = _fillSlidingWindow(context);
      return LogicalTaskResponse(
        resumeAllSubTasks: true,
        tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
        status: TaskStatus.running,
      );
    }
    return const LogicalTaskResponse(
      resumeAllSubTasks: true,
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onCancel(LogicalTaskContext context) async =>
      const LogicalTaskResponse(
        cancelAllSubTasks: true,
        status: TaskStatus.canceled,
      );

  Future<LogicalTaskResponse> _handleInitialManifestDownloaded(
    LogicalTaskContext context,
  ) async {
    final localName =
        context.state['manifestLocalName'] as String? ?? 'initial.m3u8';
    final playlistUrl =
        context.state['manifestUrl'] as String? ?? context.task.url;

    final file = File(p.join(context.workingDirectory.path, localName));
    if (!await file.exists()) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskFileSystemException('Downloaded playlist file missing: $localName'),
      );
    }
    final content = await file.readAsString();
    final M3u8Playlist parsed;
    try {
      parsed = M3u8Parser.parse(content, Uri.parse(playlistUrl));
    } on FormatException catch (e) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('Failed to parse M3U8 playlist: ${e.message}'),
      );
    }

    return switch (parsed) {
      M3u8MasterPlaylist() => _handleMasterPlaylist(context, parsed),
      M3u8MediaPlaylist() => _handleDirectMediaPlaylist(
        context,
        parsed,
        localName: localName,
        playlistUrl: playlistUrl,
      ),
    };
  }

  Future<LogicalTaskResponse> _handleMasterPlaylist(
    LogicalTaskContext context,
    M3u8MasterPlaylist parsed,
  ) async {
    final variantSelection = _readVariantSelection(context.task);
    final targetBandwidth =
        (context.task.protocolData['targetBandwidth'] as num?)?.toInt();
    final HlsVariant chosenVariant;
    try {
      chosenVariant = M3u8Parser.selectVariant(
        parsed,
        selection: variantSelection,
        targetBandwidth: targetBandwidth,
      );
    } on FormatException catch (e) {
      return LogicalTaskResponse.fail(context.task, TaskException(e.message));
    }

    final preferredAudioLanguage =
        context.task.protocolData['preferredAudioLanguage'] as String?;
    final chosenAudio = M3u8Parser.selectAudioRendition(
      parsed,
      chosenVariant,
      preferredLanguage: preferredAudioLanguage,
    );
    final hasSeparateAudio =
        chosenAudio != null &&
        chosenAudio.uri != null &&
        chosenAudio.uri != chosenVariant.uri;

    final effectiveAudioLang =
        chosenAudio?.language ??
        chosenAudio?.assocLanguage ??
        preferredAudioLanguage;
    final chosenSubtitles = M3u8Parser.selectSubtitleRenditions(
      parsed,
      chosenVariant,
      selection: _readSubtitleSelection(context.task),
      languages: _readSubtitleLanguages(context.task),
      preferredAudioLanguage: effectiveAudioLang,
    );
    final closedCaptions = M3u8Parser.selectClosedCaptionsRenditions(
      parsed,
      chosenVariant,
    );

    final outputMode = _readOutputMode(context.task);
    if (outputMode == HlsOutputMode.stitchSegments) {
      if (hasSeparateAudio) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskException(
            'HLS streams with separate audio renditions cannot be concatenated '
            'into a single file; use HlsOutputMode.localPlaylist',
          ),
        );
      }
      if (chosenSubtitles.isNotEmpty) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskException(
            'HLS subtitle renditions cannot be concatenated into a single '
            'file; use HlsOutputMode.localPlaylist or '
            'HlsSubtitleSelection.none',
          ),
        );
      }
    }

    final playlists = <Map<String, dynamic>>[
      {
        'id': 'video',
        'kind': 'video',
        'url': chosenVariant.uri.toString(),
        'workName': 'video.m3u8',
        'destSuffix': '_video.m3u8',
        'assetWorkPrefix': '',
        'assetDestPrefix': '',
      },
      if (hasSeparateAudio)
        {
          'id': 'audio',
          'kind': 'audio',
          'url': chosenAudio.uri!.toString(),
          'workName': 'audio.m3u8',
          'destSuffix': '_audio.m3u8',
          'assetWorkPrefix': 'audio_',
          'assetDestPrefix': '_audio',
        },
      for (var k = 0; k < chosenSubtitles.length; k++)
        {
          'id': 'sub_$k',
          'kind': 'subtitle',
          'url': chosenSubtitles[k].uri!.toString(),
          'workName': 'sub_$k.m3u8',
          'destSuffix': '_sub_$k.m3u8',
          'assetWorkPrefix': 'sub_${k}_',
          'assetDestPrefix': '_sub_$k',
        },
    ];

    context.state
      ..['phase'] = _phaseMediaPlaylists
      ..['isMaster'] = true
      ..['selectedVariantIndex'] = parsed.variants.indexOf(chosenVariant)
      ..['selectedAudioRenditionIndex'] = hasSeparateAudio
          ? parsed.mediaRenditions.indexOf(chosenAudio)
          : null
      ..['selectedSubtitleRenditionIndices'] = [
        for (final s in chosenSubtitles) parsed.mediaRenditions.indexOf(s),
      ]
      ..['hasClosedCaptions'] = closedCaptions.isNotEmpty
      ..['playlists'] = playlists
      ..['playlistInFlight'] = <String, int>{}
      ..['completedPlaylistIndices'] = <int>[];

    await _reconcileCompletedMediaPlaylistsOnDisk(context);
    if (_allMediaPlaylistsComplete(context)) {
      return _handleAllMediaPlaylistsDownloaded(context);
    }
    final toEnqueue = _fillMediaPlaylistWindow(context);
    return LogicalTaskResponse(
      tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
    );
  }

  Future<LogicalTaskResponse> _handleDirectMediaPlaylist(
    LogicalTaskContext context,
    M3u8MediaPlaylist parsed, {
    required String localName,
    required String playlistUrl,
  }) async {
    final descriptor = <String, dynamic>{
      'id': 'video',
      'kind': 'video',
      'url': playlistUrl,
      'workName': localName,
      'destSuffix': '',
      'assetWorkPrefix': '',
      'assetDestPrefix': '',
    };
    final validationError = _validateMediaPlaylist(
      context.task,
      parsed,
      kind: 'video',
    );
    if (validationError != null) {
      return validationError;
    }

    context.state
      ..['isMaster'] = false
      ..['hasClosedCaptions'] = false
      ..['playlists'] = [descriptor];

    return _startAssetPhase(context, [(descriptor, parsed)]);
  }

  Future<LogicalTaskResponse> _handleMediaPlaylistSubTaskComplete(
    LogicalTaskContext context,
    String subTaskId,
  ) async {
    final inFlight = _readIntMap(context, 'playlistInFlight');
    final completedIndex = inFlight.remove(subTaskId);
    context.state['playlistInFlight'] = inFlight;

    if (completedIndex != null) {
      final completed = _readIntList(context, 'completedPlaylistIndices');
      if (!completed.contains(completedIndex)) {
        completed.add(completedIndex);
        context.state['completedPlaylistIndices'] = completed;
      }
    }

    if (_allMediaPlaylistsComplete(context)) {
      return _handleAllMediaPlaylistsDownloaded(context);
    }

    final toEnqueue = _fillMediaPlaylistWindow(context);
    return LogicalTaskResponse(
      tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
    );
  }

  Future<LogicalTaskResponse> _handleAllMediaPlaylistsDownloaded(
    LogicalTaskContext context,
  ) async {
    final playlists = _readPlaylists(context);
    final workDir = context.workingDirectory.path;
    final parsedPlaylists =
        <(Map<String, dynamic> descriptor, M3u8MediaPlaylist playlist)>[];

    for (final pl in playlists) {
      final workName = pl['workName'] as String;
      final plUrl = pl['url'] as String;
      final kind = pl['kind'] as String;
      final file = File(p.join(workDir, workName));
      if (!await file.exists()) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskFileSystemException(
            'Downloaded playlist file missing: $workName',
          ),
        );
      }
      final content = await file.readAsString();
      final M3u8Playlist parsed;
      try {
        parsed = M3u8Parser.parse(content, Uri.parse(plUrl));
      } on FormatException catch (e) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskException('Failed to parse M3U8 playlist: ${e.message}'),
        );
      }
      if (parsed is M3u8MasterPlaylist) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskException('Nested master HLS playlists are not supported'),
        );
      }
      final media = parsed as M3u8MediaPlaylist;
      final validationError = _validateMediaPlaylist(
        context.task,
        media,
        kind: kind,
      );
      if (validationError != null) {
        return validationError;
      }
      parsedPlaylists.add((pl, media));
    }

    return _startAssetPhase(context, parsedPlaylists);
  }

  LogicalTaskResponse? _validateMediaPlaylist(
    LogicalTask task,
    M3u8MediaPlaylist parsed, {
    required String kind,
  }) {
    final allowLive = task.protocolData['allowLivePlaylist'] as bool? ?? false;
    if (!parsed.isVod && !allowLive) {
      return LogicalTaskResponse.fail(
        task,
        TaskException(
          'Live HLS playlists without #EXT-X-ENDLIST are not supported',
        ),
      );
    }
    if (parsed.segments.isEmpty && kind != 'subtitle') {
      return LogicalTaskResponse.fail(
        task,
        TaskException('HLS playlist contains no segments'),
      );
    }
    final outputMode = _readOutputMode(task);
    if (outputMode == HlsOutputMode.stitchSegments &&
        parsed.segments.any(
          (s) => s.key != null && s.key!.method.toUpperCase() != 'NONE',
        )) {
      return LogicalTaskResponse.fail(
        task,
        TaskException(
          'Encrypted HLS streams cannot be concatenated without decryption; '
          'use HlsOutputMode.localPlaylist',
        ),
      );
    }
    return null;
  }

  Future<LogicalTaskResponse> _startAssetPhase(
    LogicalTaskContext context,
    List<(Map<String, dynamic> descriptor, M3u8MediaPlaylist playlist)>
    parsedPlaylists,
  ) async {
    final assets = _buildMultiPlaylistAssetList(parsedPlaylists);
    context.state
      ..['phase'] = _phaseAssets
      ..['assets'] = assets
      ..['inFlight'] = <String, int>{}
      ..['completedIndices'] = <int>[];

    await _reconcileCompletedFilesOnDisk(context);
    if (_allAssetsComplete(context)) {
      return _finalizeHlsOutput(context);
    }
    final toEnqueue = _fillSlidingWindow(context);
    return LogicalTaskResponse(
      tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
    );
  }

  Future<LogicalTaskResponse> _handleAssetDownloaded(
    LogicalTaskContext context,
    String subTaskId,
  ) async {
    final inFlight = _readIntMap(context, 'inFlight');
    final completedIndex = inFlight.remove(subTaskId);
    context.state['inFlight'] = inFlight;

    if (completedIndex != null) {
      final completed = _readIntList(context, 'completedIndices');
      if (!completed.contains(completedIndex)) {
        completed.add(completedIndex);
        context.state['completedIndices'] = completed;
      }
    }

    if (_allAssetsComplete(context)) {
      return _finalizeHlsOutput(context);
    }

    final toEnqueue = _fillSlidingWindow(context);
    return LogicalTaskResponse(
      tasksToEnqueue: toEnqueue.isEmpty ? null : toEnqueue,
    );
  }

  LogicalTaskResponse _failFromSubTask(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) {
    final message = switch (update.exception) {
      final TaskException ex => ex.description,
      null =>
        'HLS sub-task ${update.task.taskId} ended with ${update.status.name}',
    };
    return LogicalTaskResponse.fail(
      context.task,
      update.exception ?? TaskException(message),
    );
  }

  List<Map<String, dynamic>> _buildMultiPlaylistAssetList(
    List<(Map<String, dynamic> descriptor, M3u8MediaPlaylist playlist)>
    parsedPlaylists,
  ) {
    final items = <Map<String, dynamic>>[];

    for (final (pl, playlist) in parsedPlaylists) {
      final plId = pl['id'] as String;
      final plKind = pl['kind'] as String;
      final workPrefix = pl['assetWorkPrefix'] as String? ?? '';
      final destPrefix = pl['assetDestPrefix'] as String? ?? '';

      final keyWorkNames = <String, String>{};
      final mapWorkNames = <String, String>{};

      for (final seg in playlist.segments) {
        final key = seg.key;
        if (key != null &&
            key.uri != null &&
            key.method.toUpperCase() != 'NONE') {
          final keyUri = key.uri!.toString();
          if (!keyWorkNames.containsKey(keyUri)) {
            final idx = keyWorkNames.length;
            final name = '${workPrefix}key_$idx.bin';
            keyWorkNames[keyUri] = name;
            items.add({
              'playlistId': plId,
              'playlistKind': plKind,
              'kind': 'key',
              'url': keyUri,
              'workName': name,
              'destSuffix': '${destPrefix}_key_$idx.bin',
              'duration': 0.0,
            });
          }
        }
        final initMap = seg.initMap;
        if (initMap != null) {
          final mapUri = initMap.uri.toString();
          if (!mapWorkNames.containsKey(mapUri)) {
            final idx = mapWorkNames.length;
            final ext = _safeExtension(initMap.uri.path, '.mp4');
            final name = '${workPrefix}init_$idx$ext';
            mapWorkNames[mapUri] = name;
            items.add({
              'playlistId': plId,
              'playlistKind': plKind,
              'kind': 'map',
              'url': mapUri,
              'workName': name,
              'destSuffix': '${destPrefix}_init_$idx$ext',
              'duration': 0.0,
              if (initMap.byteRange != null)
                'rangeHeader': initMap.byteRange!.toRangeHeader(
                  initMap.byteRange!.resolveStart(0),
                ),
            });
          }
        }
      }

      final fallbackExt = switch (plKind) {
        'audio' => '.aac',
        'subtitle' => '.vtt',
        _ => '.ts',
      };
      var segOrdinal = 0;
      for (final seg in playlist.segments) {
        final ext = _safeExtension(seg.uri.path, fallbackExt);
        final padded = segOrdinal.toString().padLeft(5, '0');
        items.add({
          'playlistId': plId,
          'playlistKind': plKind,
          'kind': 'segment',
          'segmentIndex': segOrdinal,
          'url': seg.uri.toString(),
          'workName': '${workPrefix}seg_$padded$ext',
          'destSuffix': '${destPrefix}_seg_$padded$ext',
          'duration': seg.duration,
          if (seg.byteRange != null)
            'rangeHeader': seg.byteRange!.toRangeHeader(
              seg.byteRange!.resolveStart(0),
            ),
        });
        segOrdinal++;
      }
    }

    // Assign progress weights summing to <= 0.90 (after manifest weights) so
    // weighted progress smoothly approaches ~0.96 before reaching 1.0 on finish.
    const availableWeight = 0.90;
    final auxItems = <Map<String, dynamic>>[];
    final subtitleSegs = <Map<String, dynamic>>[];
    final audioSegs = <Map<String, dynamic>>[];
    final videoSegs = <Map<String, dynamic>>[];

    for (final item in items) {
      if (item['kind'] != 'segment') {
        auxItems.add(item);
      } else {
        switch (item['playlistKind']) {
          case 'subtitle':
            subtitleSegs.add(item);
          case 'audio':
            audioSegs.add(item);
          default:
            videoSegs.add(item);
        }
      }
    }

    const auxWeightEach = 0.005;
    final totalAuxWeight = (auxItems.length * auxWeightEach).clamp(0.0, 0.10);
    final auxWeight = auxItems.isEmpty ? 0.0 : totalAuxWeight / auxItems.length;
    for (final item in auxItems) {
      item['weight'] = auxWeight;
    }

    final subtitleBudget = subtitleSegs.isEmpty
        ? 0.0
        : math.min(0.05, subtitleSegs.length * 0.002);
    final remaining = availableWeight - totalAuxWeight - subtitleBudget;
    final audioBudget = audioSegs.isEmpty
        ? 0.0
        : (videoSegs.isEmpty ? remaining : remaining * 0.15);
    final videoBudget = videoSegs.isEmpty ? 0.0 : remaining - audioBudget;

    void assignSegmentWeights(List<Map<String, dynamic>> segs, double budget) {
      if (segs.isEmpty) {
        return;
      }
      final totalDur = segs.fold<double>(
        0.0,
        (sum, e) => sum + ((e['duration'] as num).toDouble()),
      );
      for (final seg in segs) {
        seg['weight'] = totalDur > 0
            ? budget * ((seg['duration'] as num).toDouble() / totalDur)
            : budget / segs.length;
      }
    }

    assignSegmentWeights(subtitleSegs, subtitleBudget);
    assignSegmentWeights(audioSegs, audioBudget);
    assignSegmentWeights(videoSegs, videoBudget);

    return items;
  }

  Future<void> _reconcileCompletedMediaPlaylistsOnDisk(
    LogicalTaskContext context,
  ) async {
    final playlists = _readPlaylists(context);
    final completed = _readIntList(context, 'completedPlaylistIndices').toSet();
    final workDir = context.workingDirectory.path;
    for (var i = 0; i < playlists.length; i++) {
      if (completed.contains(i)) {
        continue;
      }
      final workName = playlists[i]['workName'] as String;
      final file = File(p.join(workDir, workName));
      if (await file.exists() && await file.length() > 0) {
        completed.add(i);
      }
    }
    final inFlight = _readIntMap(context, 'playlistInFlight')
      ..removeWhere((_, idx) => completed.contains(idx));
    context.state['playlistInFlight'] = inFlight;
    context.state['completedPlaylistIndices'] = completed.toList()..sort();
  }

  Future<void> _reconcileCompletedFilesOnDisk(
    LogicalTaskContext context,
  ) async {
    final assets = _readAssets(context);
    final completed = _readIntList(context, 'completedIndices').toSet();
    final workDir = context.workingDirectory.path;
    for (var i = 0; i < assets.length; i++) {
      if (completed.contains(i)) {
        continue;
      }
      final workName = assets[i]['workName'] as String;
      final file = File(p.join(workDir, workName));
      if (await file.exists() && await file.length() > 0) {
        completed.add(i);
      }
    }
    final inFlight = _readIntMap(context, 'inFlight')
      ..removeWhere((_, idx) => completed.contains(idx));
    context.state['inFlight'] = inFlight;
    context.state['completedIndices'] = completed.toList()..sort();
  }

  List<LogicalSubTaskRequest> _fillMediaPlaylistWindow(
    LogicalTaskContext context,
  ) {
    final playlists = _readPlaylists(context);
    final inFlight = _readIntMap(context, 'playlistInFlight');
    final completed = _readIntList(context, 'completedPlaylistIndices').toSet();
    final inFlightIndices = inFlight.values.toSet();
    final limit = _readMaxConcurrent(context.task);
    final weight = playlists.isEmpty
        ? 0.0
        : _mediaPlaylistsTotalWeight / playlists.length;

    final requests = <LogicalSubTaskRequest>[];
    for (var i = 0; i < playlists.length; i++) {
      if (inFlight.length >= limit) {
        break;
      }
      if (completed.contains(i) || inFlightIndices.contains(i)) {
        continue;
      }
      final pl = playlists[i];
      final subTask = _buildWorkDownloadTask(
        context: context,
        subIdSuffix: 'playlist_$i',
        url: pl['url'] as String,
        filename: pl['workName'] as String,
      );
      inFlight[subTask.taskId] = i;
      inFlightIndices.add(i);
      requests.add(LogicalSubTaskRequest(subTask, progressWeight: weight));
    }

    context.state['playlistInFlight'] = inFlight;
    return requests;
  }

  List<LogicalSubTaskRequest> _fillSlidingWindow(LogicalTaskContext context) {
    final assets = _readAssets(context);
    final inFlight = _readIntMap(context, 'inFlight');
    final completed = _readIntList(context, 'completedIndices').toSet();
    final inFlightIndices = inFlight.values.toSet();
    final limit = _readMaxConcurrent(context.task);

    final requests = <LogicalSubTaskRequest>[];
    for (var i = 0; i < assets.length; i++) {
      if (inFlight.length >= limit) {
        break;
      }
      if (completed.contains(i) || inFlightIndices.contains(i)) {
        continue;
      }
      final asset = assets[i];
      final rangeHeader = asset['rangeHeader'] as String?;
      final subTask = _buildWorkDownloadTask(
        context: context,
        subIdSuffix: 'asset_$i',
        url: asset['url'] as String,
        filename: asset['workName'] as String,
        extraHeaders: rangeHeader != null ? {'Range': rangeHeader} : null,
      );
      inFlight[subTask.taskId] = i;
      inFlightIndices.add(i);
      final weight = (asset['weight'] as num?)?.toDouble();
      requests.add(LogicalSubTaskRequest(subTask, progressWeight: weight));
    }

    context.state['inFlight'] = inFlight;
    return requests;
  }

  Future<LogicalTaskResponse> _finalizeHlsOutput(
    LogicalTaskContext context,
  ) async {
    final assets = _readAssets(context);
    final workDir = context.workingDirectory.path;
    final destFile = File(context.filePath(context.task));
    await destFile.parent.create(recursive: true);

    await switch (_readOutputMode(context.task)) {
      .stitchSegments => _writeStitchedOutput(assets, workDir, destFile),
      .localPlaylist => _writeLocalPlaylistOutput(
        context,
        assets,
        workDir,
        destFile,
      ),
    };

    return const LogicalTaskResponse(
      status: TaskStatus.complete,
      progress: 1.0,
    );
  }

  Future<void> _writeStitchedOutput(
    List<Map<String, dynamic>> assets,
    String workDir,
    File destFile,
  ) async {
    final partFile = File('${destFile.path}.part');
    final sink = partFile.openWrite();
    try {
      for (final asset in assets) {
        if (asset['kind'] == 'key') {
          continue;
        }
        final src = File(p.join(workDir, asset['workName'] as String));
        if (!await src.exists()) {
          throw TaskFileSystemException(
            'Missing downloaded HLS asset: ${asset['workName']}',
          );
        }
        await sink.addStream(src.openRead());
      }
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (await destFile.exists()) {
      await destFile.delete();
    }
    await partFile.rename(destFile.path);
  }

  Future<void> _writeLocalPlaylistOutput(
    LogicalTaskContext context,
    List<Map<String, dynamic>> assets,
    String workDir,
    File destFile,
  ) async {
    final isMaster = context.state['isMaster'] as bool? ?? false;
    final hasClosedCaptions =
        context.state['hasClosedCaptions'] as bool? ?? false;
    final playlists = _readPlaylists(context);
    final needsMasterOutput =
        isMaster && (playlists.length > 1 || hasClosedCaptions);

    final destStem = p.basenameWithoutExtension(context.task.filename);
    final keyUriMapByPlaylist = <String, Map<String, String>>{};
    final mapUriMapByPlaylist = <String, Map<String, String>>{};
    final segmentLocalUrisByPlaylist = <String, List<String>>{};

    for (final asset in assets) {
      final playlistId = asset['playlistId'] as String? ?? 'video';
      final kind = asset['kind'] as String;
      final workName = asset['workName'] as String;
      final destFilename = '$destStem${asset['destSuffix']}';
      final srcFile = File(p.join(workDir, workName));
      final targetFile = File(p.join(destFile.parent.path, destFilename));
      await srcFile.copy(targetFile.path);

      switch (kind) {
        case 'key':
          keyUriMapByPlaylist.putIfAbsent(
            playlistId,
            () => <String, String>{},
          )[asset['url'] as String] = destFilename;
        case 'map':
          mapUriMapByPlaylist.putIfAbsent(
            playlistId,
            () => <String, String>{},
          )[asset['url'] as String] = destFilename;
        case 'segment':
          segmentLocalUrisByPlaylist
              .putIfAbsent(playlistId, () => <String>[])
              .add(destFilename);
      }
    }

    if (!needsMasterOutput) {
      final pl = playlists.first;
      final plId = pl['id'] as String;
      final plLocalName = pl['workName'] as String;
      final plUrl = pl['url'] as String;
      final rawPlaylist = await File(p.join(workDir, plLocalName))
          .readAsString();
      final rewritten = M3u8Parser.rewriteMediaPlaylist(
        rawPlaylist,
        Uri.parse(plUrl),
        segmentLocalUris: segmentLocalUrisByPlaylist[plId] ?? const [],
        keyUriMap: keyUriMapByPlaylist[plId] ?? const {},
        mapUriMap: mapUriMapByPlaylist[plId] ?? const {},
      );
      await _writeAtomicFile(destFile, rewritten);
      return;
    }

    final manifestLocalName =
        context.state['manifestLocalName'] as String? ?? 'initial.m3u8';
    final manifestUrl =
        context.state['manifestUrl'] as String? ?? context.task.url;
    final rawMaster = await File(p.join(workDir, manifestLocalName))
        .readAsString();
    final sourceMaster = M3u8Parser.parse(
      rawMaster,
      Uri.parse(manifestUrl),
    ) as M3u8MasterPlaylist;

    final variantIndex = (context.state['selectedVariantIndex'] as num).toInt();
    final chosenVariant = sourceMaster.variants[variantIndex];
    final audioIdx = (context.state['selectedAudioRenditionIndex'] as num?)
        ?.toInt();
    final chosenAudio = audioIdx != null
        ? sourceMaster.mediaRenditions[audioIdx]
        : null;
    final subIndices = _readIntList(
      context,
      'selectedSubtitleRenditionIndices',
    );
    final chosenSubtitles = [
      for (final idx in subIndices) sourceMaster.mediaRenditions[idx],
    ];
    final closedCaptions = M3u8Parser.selectClosedCaptionsRenditions(
      sourceMaster,
      chosenVariant,
    );

    late String localVariantPlaylistUri;
    String? localAudioPlaylistUri;
    final subtitleEntries =
        <(HlsMediaRendition rendition, String localPlaylistUri)>[];
    var subCounter = 0;

    for (final pl in playlists) {
      final plId = pl['id'] as String;
      final plKind = pl['kind'] as String;
      final plLocalName = pl['workName'] as String;
      final plUrl = pl['url'] as String;
      final localChildFilename = '$destStem${pl['destSuffix']}';

      final rawPlaylist = await File(p.join(workDir, plLocalName))
          .readAsString();
      final rewritten = M3u8Parser.rewriteMediaPlaylist(
        rawPlaylist,
        Uri.parse(plUrl),
        segmentLocalUris: segmentLocalUrisByPlaylist[plId] ?? const [],
        keyUriMap: keyUriMapByPlaylist[plId] ?? const {},
        mapUriMap: mapUriMapByPlaylist[plId] ?? const {},
      );
      final targetChildFile = File(
        p.join(destFile.parent.path, localChildFilename),
      );
      await _writeAtomicFile(targetChildFile, rewritten);

      switch (plKind) {
        case 'video':
          localVariantPlaylistUri = localChildFilename;
        case 'audio':
          localAudioPlaylistUri = localChildFilename;
        case 'subtitle':
          subtitleEntries.add((
            chosenSubtitles[subCounter++],
            localChildFilename,
          ));
      }
    }

    final masterContent = M3u8Parser.buildLocalMasterPlaylist(
      variant: chosenVariant,
      localVariantPlaylistUri: localVariantPlaylistUri,
      audioRendition: chosenAudio,
      localAudioPlaylistUri: localAudioPlaylistUri,
      subtitleRenditions: subtitleEntries,
      closedCaptionsRenditions: closedCaptions,
      version: sourceMaster.version,
      independentSegments: sourceMaster.independentSegments,
    );
    await _writeAtomicFile(destFile, masterContent);
  }

  Future<void> _writeAtomicFile(File target, String contents) async {
    final part = File('${target.path}.part');
    await part.writeAsString(contents, flush: true);
    if (await target.exists()) {
      await target.delete();
    }
    await part.rename(target.path);
  }

  DownloadTask _buildWorkDownloadTask({
    required LogicalTaskContext context,
    required String subIdSuffix,
    required String url,
    required String filename,
    Map<String, String>? extraHeaders,
  }) {
    final parent = context.task;
    final subTaskRetries =
        (parent.protocolData['subTaskRetries'] as num?)?.toInt() ??
        parent.retries;
    final mergedHeaders = <String, String>{...parent.headers, ...?extraHeaders};
    return DownloadTask(
      taskId: '${parent.taskId}__$subIdSuffix',
      url: url,
      filename: filename,
      headers: mergedHeaders,
      directory: context.workingDirectoryRelativePath,
      baseDirectory: BaseDirectory.applicationSupport,
      group: '${parent.group}.hls_sub',
      updates: Updates.statusAndProgress,
      requiresWiFi: parent.requiresWiFi,
      retries: subTaskRetries,
      allowPause: parent.allowPause,
      priority: parent.priority,
    );
  }

  HlsVariantSelection _readVariantSelection(LogicalTask task) {
    final raw = task.protocolData['variantSelection'] as String?;
    return HlsVariantSelection.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => HlsVariantSelection.highestBandwidth,
    );
  }

  HlsSubtitleSelection _readSubtitleSelection(LogicalTask task) {
    final raw = task.protocolData['subtitleSelection'] as String?;
    return HlsSubtitleSelection.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => HlsSubtitleSelection.defaultOnly,
    );
  }

  List<String>? _readSubtitleLanguages(LogicalTask task) {
    final raw = task.protocolData['subtitleLanguages'];
    if (raw is! List) {
      return null;
    }
    return raw.map((e) => e.toString()).toList(growable: false);
  }

  HlsOutputMode _readOutputMode(LogicalTask task) {
    final raw = task.protocolData['outputMode'] as String?;
    return HlsOutputMode.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => HlsOutputMode.localPlaylist,
    );
  }

  int _readMaxConcurrent(LogicalTask task) =>
      ((task.protocolData['maxConcurrentSegments'] as num?)?.toInt() ?? 4)
          .clamp(1, 16);

  List<Map<String, dynamic>> _readPlaylists(LogicalTaskContext context) =>
      (context.state['playlists'] as List? ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList(growable: false);

  List<Map<String, dynamic>> _readAssets(LogicalTaskContext context) =>
      (context.state['assets'] as List? ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList(growable: false);

  Map<String, int> _readIntMap(LogicalTaskContext context, String key) {
    final raw = context.state[key] as Map? ?? const {};
    return {
      for (final entry in raw.entries)
        entry.key.toString(): (entry.value as num).toInt(),
    };
  }

  List<int> _readIntList(LogicalTaskContext context, String key) =>
      (context.state[key] as List? ?? const [])
          .map((e) => (e as num).toInt())
          .toList();

  bool _allMediaPlaylistsComplete(LogicalTaskContext context) {
    final playlists = context.state['playlists'] as List? ?? const [];
    final completed = _readIntList(context, 'completedPlaylistIndices').toSet();
    return playlists.isNotEmpty && completed.length >= playlists.length;
  }

  bool _allAssetsComplete(LogicalTaskContext context) {
    final assets = context.state['assets'] as List? ?? const [];
    final completed = _readIntList(context, 'completedIndices').toSet();
    return assets.isNotEmpty && completed.length >= assets.length;
  }

  String _safeExtension(String urlPath, String fallback) {
    final ext = p.posix.extension(urlPath);
    if (ext.isEmpty || ext.length > 8) {
      return fallback;
    }
    return ext;
  }
}
