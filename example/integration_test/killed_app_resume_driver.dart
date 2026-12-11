// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const int _expectedFileSize = 59673498; // assets/57MB-test.ZIP

String get _serverHostPort =>
    Platform.isAndroid ? '10.0.2.2:8080' : '127.0.0.1:8080';

Future<void> _postEvent(Map<String, dynamic> payload) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(
      Uri.parse('http://$_serverHostPort/callback_event'),
    );
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(payload));
    final response = await request.close();
    await response.drain<void>();
  } catch (e) {
    print('Failed to post resume test event: $e');
  } finally {
    client.close(force: true);
  }
}

Future<File> _markerFile() async {
  final dir = await getApplicationDocumentsDirectory();
  return File(p.join(dir.path, 'killed_app_resume_marker.json'));
}

Future<void> _runPausePhase(File marker) async {
  await FileDownloader().reset();
  final progressCompleter = Completer<void>();
  final pausedCompleter = Completer<void>();
  var lastStatus = TaskStatus.enqueued;

  final task = DownloadTask(
    url: 'http://$_serverHostPort/files/57MB-test.ZIP',
    filename: 'killed_app_resume_test.zip',
    updates: Updates.statusAndProgress,
    allowPause: true,
  );

  final destFile = File(await task.filePath());
  if (destFile.existsSync()) {
    destFile.deleteSync();
  }

  FileDownloader().registerCallbacks(
    taskStatusCallback: (update) {
      if (update.task.taskId != task.taskId) return;
      lastStatus = update.status;
      if (update.status == TaskStatus.paused && !pausedCompleter.isCompleted) {
        pausedCompleter.complete();
      }
    },
    taskProgressCallback: (update) {
      if (update.task.taskId != task.taskId) return;
      if (update.progress > 0 && !progressCompleter.isCompleted) {
        progressCompleter.complete();
      }
    },
  );

  final enqueued = await FileDownloader().enqueue(task);
  if (!enqueued) {
    await _postEvent({
      'event': 'resume_error',
      'phase': 'pause',
      'error': 'enqueue returned false',
      'pid': pid,
    });
    return;
  }

  await progressCompleter.future.timeout(const Duration(seconds: 30));
  final canResumeBeforePause = await FileDownloader().taskCanResume(task);
  final pauseAccepted = await FileDownloader().pause(task);
  await pausedCompleter.future.timeout(const Duration(seconds: 20));
  final canResumeAfterPause = await FileDownloader().taskCanResume(task);
  final pausedTasks = await FileDownloader().allTasks();
  final foundInAllTasks = pausedTasks.any((t) => t.taskId == task.taskId);

  if (!canResumeBeforePause ||
      !pauseAccepted ||
      lastStatus != TaskStatus.paused ||
      !canResumeAfterPause ||
      !foundInAllTasks) {
    await _postEvent({
      'event': 'resume_error',
      'phase': 'pause',
      'error':
          'Pause assertions failed: canResumeBefore=$canResumeBeforePause, '
          'pauseAccepted=$pauseAccepted, lastStatus=$lastStatus, '
          'canResumeAfter=$canResumeAfterPause, foundInAllTasks=$foundInAllTasks',
      'pid': pid,
    });
    return;
  }

  await marker.writeAsString(
    jsonEncode({'task': task.toJson(), 'pausedPid': pid}),
    flush: true,
  );

  await _postEvent({'event': 'paused', 'taskId': task.taskId, 'pid': pid});
}

Future<void> _runResumePhase(File marker) async {
  final raw = jsonDecode(await marker.readAsString()) as Map<String, dynamic>;
  await marker.delete();
  final task = Task.createFromJson(
    Map<String, dynamic>.from(raw['task'] as Map),
  );
  final pausedPid = raw['pausedPid'];

  final canResumeAfterRestart = await FileDownloader().taskCanResume(task);
  final tasksBeforeResume = await FileDownloader().allTasks();
  final foundBeforeResume = tasksBeforeResume.any(
    (t) => t.taskId == task.taskId,
  );

  if (!canResumeAfterRestart || !foundBeforeResume) {
    await _postEvent({
      'event': 'resume_error',
      'phase': 'resume',
      'error':
          'Post-kill state missing: canResume=$canResumeAfterRestart, '
          'foundInAllTasks=$foundBeforeResume',
      'pid': pid,
    });
    return;
  }

  final completeCompleter = Completer<TaskStatusUpdate>();
  FileDownloader().registerCallbacks(
    taskStatusCallback: (update) {
      if (update.task.taskId == task.taskId && update.status.isFinalState) {
        if (!completeCompleter.isCompleted) {
          completeCompleter.complete(update);
        }
      }
    },
  );

  final resumed = await FileDownloader().resume(task);
  if (!resumed) {
    await _postEvent({
      'event': 'resume_error',
      'phase': 'resume',
      'error': 'FileDownloader().resume(task) returned false',
      'pid': pid,
    });
    return;
  }

  final finalUpdate = await completeCompleter.future.timeout(
    const Duration(seconds: 60),
  );
  final destFile = File(await task.filePath());
  final exists = destFile.existsSync();
  final fileLength = exists ? destFile.lengthSync() : -1;
  final canResumeAfterComplete = await FileDownloader().taskCanResume(task);
  final remainingTasks = await FileDownloader().allTasks();
  if (exists) {
    destFile.deleteSync();
  }

  if (finalUpdate.status != TaskStatus.complete ||
      !exists ||
      fileLength != _expectedFileSize ||
      canResumeAfterComplete ||
      remainingTasks.any((t) => t.taskId == task.taskId)) {
    await _postEvent({
      'event': 'resume_error',
      'phase': 'resume',
      'error':
          'Completion verification failed: status=${finalUpdate.status}, '
          'exists=$exists, size=$fileLength (expected $_expectedFileSize), '
          'canResumeAfter=$canResumeAfterComplete, '
          'remaining=${remainingTasks.length}',
      'pid': pid,
    });
    return;
  }

  await _postEvent({
    'event': 'resume_complete',
    'taskId': task.taskId,
    'status': finalUpdate.status.name,
    'fileLength': fileLength,
    'pausedPid': pausedPid,
    'pid': pid,
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FileDownloader().ready;
  final marker = await _markerFile();
  if (await marker.exists()) {
    await _runResumePhase(marker);
  } else {
    await _runPausePhase(marker);
  }
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('Killed-app pause/resume test running')),
      ),
    ),
  );
}
