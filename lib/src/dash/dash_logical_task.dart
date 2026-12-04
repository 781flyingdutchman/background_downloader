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
import 'mpd_parser.dart';

/// Protocol identifier for MPEG-DASH (`.mpd`) [LogicalTask]s.
const dashProtocol = 'dash';

/// Output format produced by [DashLogicalTaskHandler] upon completion.
enum DashOutputMode {
  /// Saves local copies of all selected initialization and media segments
  /// alongside a rewritten static `.mpd` manifest at the task's destination
  /// file path.
  localManifest,

  /// Concatenates the initialization segment (if any) and media segments of a
  /// single selected track into one file at the task's destination file path.
  ///
  /// Encrypted streams (`<ContentProtection>`) and multi-track selections
  /// (for example, separate video + audio) cannot be concatenated into one file
  /// without muxing/decryption and will fail cleanly; use [localManifest],
  /// [DashTrackSelection.videoOnly], or [DashTrackSelection.audioOnly].
  stitchSegments,
}

/// Top-level entrypoint factory for [DashLogicalTaskHandler].
///
/// Annotated with `@pragma('vm:entry-point')` so Android/iOS headless background
/// engines can instantiate [DashLogicalTaskHandler] after app kill.
@pragma('vm:entry-point')
LogicalTaskHandler dashLogicalTaskHandlerFactory() => DashLogicalTaskHandler();

/// Convenience helper to register [DashLogicalTaskHandler] with
/// [FileDownloader].
Future<bool> registerDashLogicalTaskHandler({bool registerPlugins = false}) =>
    FileDownloader().registerLogicalTaskHandler(
      protocol: dashProtocol,
      factory: dashLogicalTaskHandlerFactory,
      registerPlugins: registerPlugins,
    );

/// Convenience wrapper for constructing a [LogicalTask] targeting the
/// `dash` (`.mpd`) protocol.
extension type const DashDownloadTask(LogicalTask task) implements LogicalTask {
  /// Creates an MPEG-DASH (`.mpd`) [LogicalTask] configured with [url],
  /// [trackSelection], [representationSelection], [maxConcurrentSegments], and
  /// [outputMode].
  DashDownloadTask.create({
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
    DashRepresentationSelection representationSelection =
        DashRepresentationSelection.highestBandwidth,
    int? targetBandwidth,
    DashTrackSelection trackSelection = DashTrackSelection.videoAndAudio,
    String? preferredAudioLanguage,
    int maxConcurrentSegments = 4,
    DashOutputMode outputMode = DashOutputMode.localManifest,
    int subTaskRetries = 2,
    bool allowDynamicManifest = false,
  }) : task = LogicalTask(
         protocol: dashProtocol,
         url: url,
         taskId: taskId,
         filename: filename ?? 'manifest.mpd',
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
           'representationSelection': representationSelection.name,
           'targetBandwidth': ?targetBandwidth,
           'trackSelection': trackSelection.name,
           'preferredAudioLanguage': ?preferredAudioLanguage,
           'maxConcurrentSegments': maxConcurrentSegments.clamp(1, 16),
           'outputMode': outputMode.name,
           'subTaskRetries': subTaskRetries,
           'allowDynamicManifest': allowDynamicManifest,
         },
       );
}

/// Pure-Dart [LogicalTaskHandler] that downloads MPEG-DASH (`.mpd`)
/// presentations (`SegmentTemplate`, `SegmentTimeline`, `SegmentList`, and
/// `SegmentBase` / `BaseURL`), including multi-track video+audio selection,
/// duration-weighted progress, and sliding-window concurrency.
final class DashLogicalTaskHandler extends LogicalTaskHandler {
  static const _phaseManifest = 'manifest';
  static const _phaseAssets = 'assets';
  static const _manifestLocalName = 'manifest.mpd';
  static const _manifestWeight = 0.03;

  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final task = context.task;
    if (!isValidHttpUrl(task.url)) {
      return LogicalTaskResponse.fail(
        task,
        TaskUrlException('Invalid DASH manifest URL: "${task.url}"'),
      );
    }
    final manifestTask = _buildWorkDownloadTask(
      context: context,
      subIdSuffix: 'manifest',
      url: task.url,
      filename: _manifestLocalName,
    );
    context.state
      ..['phase'] = _phaseManifest
      ..['manifestUrl'] = task.url
      ..['manifestLocalName'] = _manifestLocalName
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
        _phaseManifest => _handleManifestDownloaded(context),
        _phaseAssets => _handleAssetDownloaded(context, update.task.taskId),
        _ => LogicalTaskResponse.fail(
          context.task,
          TaskException('Unexpected DASH phase "$phase"'),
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
        return _finalizeDashOutput(context);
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

  Future<LogicalTaskResponse> _handleManifestDownloaded(
    LogicalTaskContext context,
  ) async {
    final localName =
        context.state['manifestLocalName'] as String? ?? _manifestLocalName;
    final manifestUrl =
        context.state['manifestUrl'] as String? ?? context.task.url;

    final file = File(p.join(context.workingDirectory.path, localName));
    if (!await file.exists()) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskFileSystemException('Downloaded manifest file missing: $localName'),
      );
    }
    final content = await file.readAsString();
    final DashManifest parsed;
    try {
      parsed = MpdParser.parse(content, Uri.parse(manifestUrl));
    } on FormatException catch (e) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('Failed to parse MPD manifest: ${e.message}'),
      );
    }

    final allowDynamic =
        context.task.protocolData['allowDynamicManifest'] as bool? ?? false;
    if (parsed.isDynamic && !allowDynamic) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException(
          'Dynamic live DASH manifests (type="dynamic") are not supported',
        ),
      );
    }

    final List<DashSelectedTrack> selectedTracks;
    try {
      selectedTracks = _selectTracksForTask(parsed, context.task);
    } on FormatException catch (e) {
      return LogicalTaskResponse.fail(context.task, TaskException(e.message));
    }

    final outputMode = _readOutputMode(context.task);
    if (outputMode == DashOutputMode.stitchSegments) {
      if (selectedTracks.length > 1) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskException(
            'stitchSegments only supports a single track; use '
            'DashTrackSelection.videoOnly, audioOnly, or '
            'DashOutputMode.localManifest',
          ),
        );
      }
      if (selectedTracks.any(
        (t) => t.representation.isEncrypted || t.adaptationSet.isEncrypted,
      )) {
        return LogicalTaskResponse.fail(
          context.task,
          TaskException(
            'Encrypted DASH streams cannot be concatenated without decryption; '
            'use DashOutputMode.localManifest',
          ),
        );
      }
    }

    final assets = _buildAssetList(selectedTracks);
    if (assets.isEmpty) {
      return LogicalTaskResponse.fail(
        context.task,
        TaskException('Selected DASH tracks contain no media segments'),
      );
    }

    context.state
      ..['phase'] = _phaseAssets
      ..['assets'] = assets
      ..['inFlight'] = <String, int>{}
      ..['completedIndices'] = <int>[];

    await _reconcileCompletedFilesOnDisk(context);
    if (_allAssetsComplete(context)) {
      return _finalizeDashOutput(context);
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
      return _finalizeDashOutput(context);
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
        'DASH sub-task ${update.task.taskId} ended with ${update.status.name}',
    };
    return LogicalTaskResponse.fail(
      context.task,
      update.exception ?? TaskException(message),
    );
  }

  List<Map<String, dynamic>> _buildAssetList(
    List<DashSelectedTrack> selectedTracks,
  ) {
    final items = <Map<String, dynamic>>[];

    for (var t = 0; t < selectedTracks.length; t++) {
      final track = selectedTracks[t];
      final rep = track.representation;
      final trackPrefix = 't${t}_${track.trackRole}';
      final destPrefix = '_${track.trackRole}';

      final init = rep.initialization;
      if (init != null) {
        final ext = _safeExtension(init.uri.path, '.mp4');
        items.add({
          'kind': 'init',
          'trackKey': track.key,
          'url': init.uri.toString(),
          'workName': '${trackPrefix}_init$ext',
          'destSuffix': '${destPrefix}_init$ext',
          'duration': 0.0,
          if (init.byteRange != null)
            'rangeHeader': init.byteRange!.rangeHeader,
        });
      }

      for (var i = 0; i < rep.segments.length; i++) {
        final seg = rep.segments[i];
        final ext = _safeExtension(seg.uri.path, '.m4s');
        final padded = i.toString().padLeft(5, '0');
        items.add({
          'kind': 'segment',
          'trackKey': track.key,
          'segmentIndex': i,
          'url': seg.uri.toString(),
          'workName': '${trackPrefix}_seg_$padded$ext',
          'destSuffix': '${destPrefix}_seg_$padded$ext',
          'duration': seg.duration,
          if (seg.byteRange != null) 'rangeHeader': seg.byteRange!.rangeHeader,
        });
      }
    }

    const availableWeight = 0.95;
    final nonSegCount = items.where((e) => e['kind'] != 'segment').length;
    const auxWeightEach = 0.01;
    final totalAuxWeight = (nonSegCount * auxWeightEach).clamp(0.0, 0.15);
    final segBudget = availableWeight - totalAuxWeight;
    final totalDuration = items
        .where((e) => e['kind'] == 'segment')
        .fold<double>(0.0, (sum, e) => sum + (e['duration'] as num).toDouble());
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

  Future<LogicalTaskResponse> _finalizeDashOutput(
    LogicalTaskContext context,
  ) async {
    final assets = _readAssets(context);
    final workDir = context.workingDirectory.path;
    final destFile = File(context.filePath(context.task));
    await destFile.parent.create(recursive: true);

    await switch (_readOutputMode(context.task)) {
      .stitchSegments => _writeStitchedOutput(assets, workDir, destFile),
      .localManifest => _writeLocalManifestOutput(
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
        final src = File(p.join(workDir, asset['workName'] as String));
        if (!await src.exists()) {
          throw TaskFileSystemException(
            'Missing downloaded DASH asset: ${asset['workName']}',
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

  Future<void> _writeLocalManifestOutput(
    LogicalTaskContext context,
    List<Map<String, dynamic>> assets,
    String workDir,
    File destFile,
  ) async {
    final localName =
        context.state['manifestLocalName'] as String? ?? _manifestLocalName;
    final manifestUrl =
        context.state['manifestUrl'] as String? ?? context.task.url;
    final rawManifest = await File(p.join(workDir, localName)).readAsString();
    final sourceManifest = MpdParser.parse(rawManifest, Uri.parse(manifestUrl));
    final selectedTracks = _selectTracksForTask(sourceManifest, context.task);

    final destStem = p.basenameWithoutExtension(context.task.filename);
    final localInitFilenames = <String, String?>{};
    final localSegmentFilenames = <String, List<String>>{};

    for (final asset in assets) {
      final trackKey = asset['trackKey'] as String;
      final kind = asset['kind'] as String;
      final workName = asset['workName'] as String;
      final destFilename = '$destStem${asset['destSuffix']}';
      final srcFile = File(p.join(workDir, workName));
      final targetFile = File(p.join(destFile.parent.path, destFilename));
      await srcFile.copy(targetFile.path);

      switch (kind) {
        case 'init':
          localInitFilenames[trackKey] = destFilename;
        case 'segment':
          localSegmentFilenames
              .putIfAbsent(trackKey, () => <String>[])
              .add(destFilename);
      }
    }

    final localMpd = MpdParser.buildLocalManifest(
      sourceManifest: sourceManifest,
      selectedTracks: selectedTracks,
      localInitFilenames: localInitFilenames,
      localSegmentFilenames: localSegmentFilenames,
    );
    final tempManifest = File('${destFile.path}.part');
    await tempManifest.writeAsString(localMpd, flush: true);
    if (await destFile.exists()) {
      await destFile.delete();
    }
    await tempManifest.rename(destFile.path);
  }

  List<DashSelectedTrack> _selectTracksForTask(
    DashManifest manifest,
    LogicalTask task,
  ) {
    final targetBandwidth = (task.protocolData['targetBandwidth'] as num?)
        ?.toInt();
    final preferredAudioLanguage =
        task.protocolData['preferredAudioLanguage'] as String?;
    return MpdParser.selectTracks(
      manifest,
      trackSelection: _readTrackSelection(task),
      representationSelection: _readRepresentationSelection(task),
      targetBandwidth: targetBandwidth,
      preferredAudioLanguage: preferredAudioLanguage,
    );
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
      group: '${parent.group}.dash_sub',
      updates: Updates.statusAndProgress,
      requiresWiFi: parent.requiresWiFi,
      retries: subTaskRetries,
      allowPause: parent.allowPause,
      priority: parent.priority,
    );
  }

  DashRepresentationSelection _readRepresentationSelection(LogicalTask task) {
    final raw = task.protocolData['representationSelection'] as String?;
    return DashRepresentationSelection.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => DashRepresentationSelection.highestBandwidth,
    );
  }

  DashTrackSelection _readTrackSelection(LogicalTask task) {
    final raw = task.protocolData['trackSelection'] as String?;
    return DashTrackSelection.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => DashTrackSelection.videoAndAudio,
    );
  }

  DashOutputMode _readOutputMode(LogicalTask task) {
    final raw = task.protocolData['outputMode'] as String?;
    return DashOutputMode.values.firstWhere(
      (v) => v.name == raw,
      orElse: () => DashOutputMode.localManifest,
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
