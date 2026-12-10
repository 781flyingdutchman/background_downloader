import 'dart:async';
import 'dart:io';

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
  /// Encrypted streams (`#EXT-X-KEY` with `METHOD != NONE`) cannot be stitched
  /// without decryption and will fail cleanly.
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
  /// [variantSelection], [maxConcurrentSegments], and [outputMode].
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
           'maxConcurrentSegments': maxConcurrentSegments.clamp(1, 16),
           'outputMode': outputMode.name,
           'subTaskRetries': subTaskRetries,
           'allowLivePlaylist': allowLivePlaylist,
         },
       );
}

/// Pure-Dart [LogicalTaskHandler] that downloads VOD `.m3u8` HLS streams
/// (master or media playlists), including `#EXT-X-KEY`, `#EXT-X-MAP`, and
/// `#EXT-X-BYTERANGE` segments using duration-weighted progress and a
/// sliding concurrency window.
final class HlsLogicalTaskHandler extends LogicalTaskHandler {
  static const _phaseManifest = 'manifest';
  static const _phaseMediaPlaylist = 'mediaPlaylist';
  static const _phaseAssets = 'assets';
  static const _manifestWeight = 0.03;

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
        _phaseManifest || _phaseMediaPlaylist => _handlePlaylistDownloaded(
          context,
          isInitialManifest: phase == _phaseManifest,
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
    if (phase == _phaseAssets) {
      await _reconcileCompletedFilesOnDisk(context);
      final toEnqueue = _fillSlidingWindow(context);
      if (_allAssetsComplete(context)) {
        return _finalizeHlsOutput(context);
      }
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

  Future<LogicalTaskResponse> _handlePlaylistDownloaded(
    LogicalTaskContext context, {
    required bool isInitialManifest,
  }) async {
    final localName = isInitialManifest
        ? (context.state['manifestLocalName'] as String? ?? 'initial.m3u8')
        : (context.state['mediaPlaylistLocalName'] as String? ?? 'media.m3u8');
    final playlistUrl = isInitialManifest
        ? (context.state['manifestUrl'] as String? ?? context.task.url)
        : (context.state['mediaPlaylistUrl'] as String? ?? context.task.url);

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
      M3u8MasterPlaylist() => _handleMasterPlaylist(
        context,
        parsed,
        isInitialManifest: isInitialManifest,
      ),
      M3u8MediaPlaylist() => _handleMediaPlaylist(
        context,
        parsed,
        localName: localName,
        playlistUrl: playlistUrl,
      ),
    };
  }

  LogicalTaskResponse _handleMasterPlaylist(
    LogicalTaskContext context,
    M3u8MasterPlaylist parsed, {
    required bool isInitialManifest,
  }) {
    if (!isInitialManifest) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('Nested master HLS playlists are not supported'),
      );
    }
    final variantSelection = _readVariantSelection(context.task);
    final targetBandwidth =
        (context.task.protocolData['targetBandwidth'] as num?)?.toInt();
    final HlsVariant chosen;
    try {
      chosen = M3u8Parser.selectVariant(
        parsed,
        selection: variantSelection,
        targetBandwidth: targetBandwidth,
      );
    } on FormatException catch (e) {
      return LogicalTaskResponse.fail(context.task, TaskException(e.message));
    }
    final variantTask = _buildWorkDownloadTask(
      context: context,
      subIdSuffix: 'variant',
      url: chosen.uri.toString(),
      filename: 'media.m3u8',
    );
    context.state
      ..['phase'] = _phaseMediaPlaylist
      ..['mediaPlaylistUrl'] = chosen.uri.toString()
      ..['mediaPlaylistLocalName'] = 'media.m3u8';
    return LogicalTaskResponse(
      tasksToEnqueue: [
        LogicalSubTaskRequest(variantTask, progressWeight: _manifestWeight),
      ],
    );
  }

  Future<LogicalTaskResponse> _handleMediaPlaylist(
    LogicalTaskContext context,
    M3u8MediaPlaylist parsed, {
    required String localName,
    required String playlistUrl,
  }) async {
    final allowLive =
        context.task.protocolData['allowLivePlaylist'] as bool? ?? false;
    if (!parsed.isVod && !allowLive) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException(
          'Live HLS playlists without #EXT-X-ENDLIST are not supported',
        ),
      );
    }
    if (parsed.segments.isEmpty) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('HLS playlist contains no segments'),
      );
    }
    final outputMode = _readOutputMode(context.task);
    if (outputMode == HlsOutputMode.stitchSegments &&
        parsed.segments.any(
          (s) => s.key != null && s.key!.method.toUpperCase() != 'NONE',
        )) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException(
          'Encrypted HLS streams cannot be concatenated without decryption; '
          'use HlsOutputMode.localPlaylist',
        ),
      );
    }

    final assets = _buildAssetList(parsed);
    context.state
      ..['phase'] = _phaseAssets
      ..['mediaPlaylistUrl'] = playlistUrl
      ..['mediaPlaylistLocalName'] = localName
      ..['assets'] = assets
      ..['inFlight'] = <String, int>{}
      ..['completedIndices'] = <int>[]
      ..['nextPendingIndex'] = 0;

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
    final inFlight = _readInFlight(context);
    final completedIndex = inFlight.remove(subTaskId);
    context.state['inFlight'] = inFlight;

    if (completedIndex != null) {
      final completed = _readCompletedIndices(context);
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

  List<Map<String, dynamic>> _buildAssetList(M3u8MediaPlaylist playlist) {
    final keyWorkNames = <String, String>{};
    final mapWorkNames = <String, String>{};
    final items = <Map<String, dynamic>>[];

    for (final seg in playlist.segments) {
      final key = seg.key;
      if (key != null &&
          key.uri != null &&
          key.method.toUpperCase() != 'NONE') {
        final keyUri = key.uri!.toString();
        if (!keyWorkNames.containsKey(keyUri)) {
          final name = 'key_${keyWorkNames.length}.bin';
          keyWorkNames[keyUri] = name;
          items.add({
            'kind': 'key',
            'url': keyUri,
            'workName': name,
            'destSuffix': '_key_${keyWorkNames.length - 1}.bin',
            'duration': 0.0,
          });
        }
      }
      final initMap = seg.initMap;
      if (initMap != null) {
        final mapUri = initMap.uri.toString();
        if (!mapWorkNames.containsKey(mapUri)) {
          final ext = _safeExtension(initMap.uri.path, '.mp4');
          final name = 'init_${mapWorkNames.length}$ext';
          mapWorkNames[mapUri] = name;
          items.add({
            'kind': 'map',
            'url': mapUri,
            'workName': name,
            'destSuffix': '_init_${mapWorkNames.length - 1}$ext',
            'duration': 0.0,
            if (initMap.byteRange != null)
              'rangeHeader': initMap.byteRange!.toRangeHeader(
                initMap.byteRange!.resolveStart(0),
              ),
          });
        }
      }
    }

    var segOrdinal = 0;
    for (final seg in playlist.segments) {
      final ext = _safeExtension(seg.uri.path, '.ts');
      final padded = segOrdinal.toString().padLeft(5, '0');
      items.add({
        'kind': 'segment',
        'segmentIndex': segOrdinal,
        'url': seg.uri.toString(),
        'workName': 'seg_$padded$ext',
        'destSuffix': '_seg_$padded$ext',
        'duration': seg.duration,
        if (seg.byteRange != null)
          'rangeHeader': seg.byteRange!.toRangeHeader(
            seg.byteRange!.resolveStart(0),
          ),
      });
      segOrdinal++;
    }

    // Assign progress weights summing to <= 0.90 (after manifest weights) so
    // weighted progress smoothly approaches ~0.95 before reaching 1.0 on finish.
    const availableWeight = 0.90;
    final nonSegCount = items.where((e) => e['kind'] != 'segment').length;
    const auxWeightEach = 0.005;
    final totalAuxWeight = (nonSegCount * auxWeightEach).clamp(0.0, 0.15);
    final segBudget = availableWeight - totalAuxWeight;
    final totalDuration = items
        .where((e) => e['kind'] == 'segment')
        .fold<double>(
          0.0,
          (sum, e) => sum + ((e['duration'] as num).toDouble()),
        );
    final segCount = items.length - nonSegCount;

    for (final item in items) {
      final double weight;
      if (item['kind'] != 'segment') {
        weight = nonSegCount == 0 ? 0.0 : totalAuxWeight / nonSegCount;
      } else if (totalDuration > 0) {
        weight =
            segBudget * ((item['duration'] as num).toDouble() / totalDuration);
      } else {
        weight = segBudget / segCount;
      }
      item['weight'] = weight;
    }

    return items;
  }

  Future<void> _reconcileCompletedFilesOnDisk(
    LogicalTaskContext context,
  ) async {
    final assets = _readAssets(context);
    final completed = _readCompletedIndices(context).toSet();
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
    context.state['completedIndices'] = completed.toList()..sort();
  }

  List<LogicalSubTaskRequest> _fillSlidingWindow(LogicalTaskContext context) {
    final assets = _readAssets(context);
    final inFlight = _readInFlight(context);
    final completed = _readCompletedIndices(context).toSet();
    final inFlightIndices = inFlight.values.toSet();
    final maxConcurrent =
        (context.task.protocolData['maxConcurrentSegments'] as num?)?.toInt() ??
        4;
    final limit = maxConcurrent.clamp(1, 16);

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
    final playlistLocalName =
        context.state['mediaPlaylistLocalName'] as String? ?? 'initial.m3u8';
    final playlistUrl =
        context.state['mediaPlaylistUrl'] as String? ?? context.task.url;
    final rawPlaylist = await File(p.join(workDir, playlistLocalName))
        .readAsString();

    final destStem = p.basenameWithoutExtension(context.task.filename);
    final keyUriMap = <String, String>{};
    final mapUriMap = <String, String>{};
    final segmentLocalUris = <String>[];

    for (final asset in assets) {
      final kind = asset['kind'] as String;
      final workName = asset['workName'] as String;
      final destFilename = '$destStem${asset['destSuffix']}';
      final srcFile = File(p.join(workDir, workName));
      final targetFile = File(p.join(destFile.parent.path, destFilename));
      await srcFile.copy(targetFile.path);

      switch (kind) {
        case 'key':
          keyUriMap[asset['url'] as String] = destFilename;
        case 'map':
          mapUriMap[asset['url'] as String] = destFilename;
        case 'segment':
          segmentLocalUris.add(destFilename);
      }
    }

    final rewritten = M3u8Parser.rewriteMediaPlaylist(
      rawPlaylist,
      Uri.parse(playlistUrl),
      segmentLocalUris: segmentLocalUris,
      keyUriMap: keyUriMap,
      mapUriMap: mapUriMap,
    );
    final tempManifest = File('${destFile.path}.part');
    await tempManifest.writeAsString(rewritten, flush: true);
    if (await destFile.exists()) {
      await destFile.delete();
    }
    await tempManifest.rename(destFile.path);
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

  HlsOutputMode _readOutputMode(LogicalTask task) {
    final raw = task.protocolData['outputMode'] as String?;
    return HlsOutputMode.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => HlsOutputMode.localPlaylist,
    );
  }

  List<Map<String, dynamic>> _readAssets(LogicalTaskContext context) =>
      (context.state['assets'] as List? ?? const [])
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList(growable: false);

  Map<String, int> _readInFlight(LogicalTaskContext context) {
    final raw = context.state['inFlight'] as Map? ?? const {};
    return {
      for (final entry in raw.entries)
        entry.key.toString(): (entry.value as num).toInt(),
    };
  }

  List<int> _readCompletedIndices(LogicalTaskContext context) =>
      (context.state['completedIndices'] as List? ?? const [])
          .map((e) => (e as num).toInt())
          .toList();

  bool _allAssetsComplete(LogicalTaskContext context) {
    final assets = context.state['assets'] as List? ?? const [];
    final completed = _readCompletedIndices(context).toSet();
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
