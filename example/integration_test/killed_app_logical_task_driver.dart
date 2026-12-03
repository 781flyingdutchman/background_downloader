// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:material_ui/material_ui.dart';

String get _serverHostPort =>
    Platform.isAndroid ? '10.0.2.2:8080' : '127.0.0.1:8080';

const _killedAppProtocol = 'killed_app_two_phase';

Future<void> _postCallbackEvent(Map<String, dynamic> payload) async {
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
    print('Failed to post callback event: $e');
  } finally {
    client.close(force: true);
  }
}

@pragma('vm:entry-point')
LogicalTaskHandler killedAppLogicalTaskHandlerFactory() =>
    _KilledAppLogicalTaskHandler();

final class _KilledAppLogicalTaskHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onEnqueue(LogicalTaskContext context) async {
    print('killedAppLogical onEnqueue for ${context.task.taskId} in pid=$pid');
    await _postCallbackEvent({
      'event': 'logical_enqueue',
      'taskId': context.task.taskId,
      'pid': pid,
    });
    context.state['phase'] = 1;
    final sub1 = DownloadTask(
      taskId: '${context.task.taskId}__phase1',
      url: 'http://$_serverHostPort/delay/8',
      filename: 'phase1.txt',
      directory: context.workingDirectoryRelativePath,
      baseDirectory: BaseDirectory.applicationSupport,
    );
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(sub1, progressWeight: 0.5)],
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async {
    final phase = (context.state['phase'] as num?)?.toInt() ?? 1;
    if (update.status != TaskStatus.complete) {
      await _postCallbackEvent({
        'event': 'logical_complete',
        'taskId': context.task.taskId,
        'status': update.status.name,
        'phase': phase,
        'pid': pid,
      });
      return LogicalTaskResponse.fail(
        context.task,
        update.exception ??
            TaskException('Phase $phase failed: ${update.status.name}'),
      );
    }
    if (phase == 1) {
      print(
        'killedAppLogical phase1 done for ${context.task.taskId} in pid=$pid',
      );
      await _postCallbackEvent({
        'event': 'logical_phase1_done',
        'taskId': context.task.taskId,
        'subStatus': update.status.name,
        'pid': pid,
      });
      context.state['phase'] = 2;
      final sub2 = DownloadTask(
        taskId: '${context.task.taskId}__phase2',
        url: 'http://$_serverHostPort/delay/1',
        filename: 'phase2.txt',
        directory: context.workingDirectoryRelativePath,
        baseDirectory: BaseDirectory.applicationSupport,
      );
      return LogicalTaskResponse(
        tasksToEnqueue: [LogicalSubTaskRequest(sub2, progressWeight: 0.5)],
      );
    }

    print(
      'killedAppLogical phase2 complete for ${context.task.taskId} in pid=$pid',
    );
    await _postCallbackEvent({
      'event': 'logical_complete',
      'taskId': context.task.taskId,
      'status': TaskStatus.complete.name,
      'pid': pid,
    });
    return const LogicalTaskResponse(
      status: TaskStatus.complete,
      progress: 1.0,
    );
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FileDownloader().ready;
  await FileDownloader().registerLogicalTaskHandler(
    protocol: _killedAppProtocol,
    factory: killedAppLogicalTaskHandlerFactory,
  );
  // Note: on iOS, background URLSession relaunches also invoke main().
  // Skip reset()/re-enqueue if our killed-app LogicalTask is already active.
  final existing = await FileDownloader().allTasks();
  final hasActiveLogical = existing.any(
    (t) => t is LogicalTask && t.protocol == _killedAppProtocol,
  );
  if (!hasActiveLogical) {
    await FileDownloader().reset();
    final task = LogicalTask(
      protocol: _killedAppProtocol,
      filename: 'killed_app_logical_out.txt',
    );
    final enqueued = await FileDownloader().enqueue(task);
    await _postCallbackEvent({
      'event': 'enqueued',
      'enqueued': enqueued,
      'taskId': task.taskId,
      'pid': pid,
    });
  }
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('Killed-app logical task test running')),
      ),
    ),
  );
}
