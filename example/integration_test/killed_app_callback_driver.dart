// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:material_ui/material_ui.dart';

String get _serverHostPort =>
    Platform.isAndroid ? '10.0.2.2:8080' : '127.0.0.1:8080';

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
Future<Task?> killedAppOnTaskStart(Task original) async {
  print('killedAppOnTaskStart for ${original.taskId} in pid=$pid');
  await _postCallbackEvent({
    'event': 'onTaskStart',
    'taskId': original.taskId,
    'pid': pid,
  });
  return original.copyWith(headers: {'X-Callback-Start': 'true'});
}

@pragma('vm:entry-point')
Future<void> killedAppOnTaskFinished(TaskStatusUpdate statusUpdate) async {
  print(
    'killedAppOnTaskFinished for ${statusUpdate.task.taskId} '
    'status=${statusUpdate.status} in pid=$pid',
  );
  await _postCallbackEvent({
    'event': 'onTaskFinished',
    'taskId': statusUpdate.task.taskId,
    'status': statusUpdate.status.name,
    'responseStatusCode': statusUpdate.responseStatusCode,
    'responseBody': statusUpdate.responseBody,
    'pid': pid,
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FileDownloader().ready;
  await FileDownloader().reset();
  final task = DownloadTask(
    url: 'http://$_serverHostPort/delay/8',
    filename: 'killed_app_callback_test.txt',
    options: TaskOptions(
      onTaskStart: killedAppOnTaskStart,
      onTaskFinished: killedAppOnTaskFinished,
    ),
  );
  final enqueued = await FileDownloader().enqueue(task);
  await _postCallbackEvent({
    'event': 'enqueued',
    'enqueued': enqueued,
    'taskId': task.taskId,
    'pid': pid,
  });
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('Killed-app callback test running')),
      ),
    ),
  );
}
