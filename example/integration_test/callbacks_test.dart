// ignore_for_file: avoid_print

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' hide equals;
import 'package:path_provider/path_provider.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import 'test_utils.dart';

const defaultFilename = 'get_result.txt';

var callbackCounter = 0;
var mainIsolateCallbackCounter = 0;
var mainIsolateCallbackCounterAtStartOfTest = 0;
var mainIsolateCallbackMessageCount = 0;
ReceivePort? receivePort;

/// Send the counter value in [callbackCounter] to the main isolate via the
/// send port registered under name 'callbackPort'
///
/// This complicated setup is required because the callbacks are call on a
/// background isolate and therefore do not change variables held at the
/// main isolate: [callbackCounter] will not change where the tests run when
/// it is changed in the callback.
/// In the test [setUp] we therefore create an isolate [ReceivePort], register
/// its [SendPort] under 'callbackPort' so it can be found by the background
/// isolate, then start listening to the receive port and update the
/// [mainIsolateCallbackCounter] with the value received.
/// When running multiple tests we do not create a new isolate for every test,
/// and because we cannot set a value in the background isolate we maintain
/// a variable [mainIsolateCallbackCounterAtStartOfTest] that holds the value
/// of [mainIsolateCallbackCounter] when the test starts. To confirm the
/// callback was called once, we therefore test (on iOS and Android):
///   expect(mainIsolateCallbackCounter,
///     equals(mainIsolateCallbackCounterAtStartOfTest + 1))
///
/// On desktop, each download runs in its own isolate, so the callback is
/// called from a 'fresh' isolate, and therefore we set the
/// mainIsolateCallbackCounterAtStartOfTest to 0 in setUp on desktop
void _sendCounterToMainIsolate() {
  final sendPort = IsolateNameServer.lookupPortByName('callbackPort');
  sendPort?.send(callbackCounter);
}

/// Define callbacks

@pragma("vm:entry-point")
Future<TaskStatusUpdate?> beforeTaskStartCallbackNoChange(Task task) async {
  callbackCounter++;
  print(
    'In beforeTaskStartCallbackNoChange. Callback counter is now $callbackCounter',
  );
  _sendCounterToMainIsolate();
  return null;
}

@pragma("vm:entry-point")
Future<TaskStatusUpdate?> beforeTaskStartCallbackCancel(Task task) async {
  callbackCounter++;
  print(
    'In beforeTaskStartCallbackCancel. Callback counter is now $callbackCounter',
  );
  _sendCounterToMainIsolate();
  return TaskStatusUpdate(task, TaskStatus.canceled, null, 'response', {
    'header': 'value',
  });
}

@pragma("vm:entry-point")
Future<Task?> onTaskStartCallbackNoChange(Task original) async {
  callbackCounter++;
  print(
    'In onTaskStartCallbackNoChange. Callback counter is now $callbackCounter',
  );
  _sendCounterToMainIsolate();
  return null;
}

@pragma("vm:entry-point")
Future<Task?> onTaskStartCallbackUrlChange(Task original) async {
  callbackCounter++;
  print(
    'In onTaskStartCallbackUrlChange. Callback counter is now $callbackCounter',
  );
  _sendCounterToMainIsolate();
  return original.copyWith(url: '$getTestUrl?json=true&param1=changed');
}

@pragma("vm:entry-point")
Future<Task?> onTaskStartCallbackHeaderChange(Task original) async {
  callbackCounter++;
  print(
    'In onTaskStartCallbackHeaderChange. Callback counter is now $callbackCounter',
  );
  _sendCounterToMainIsolate();
  return original.copyWith(headers: {'Auth': 'newBearer'});
}

@pragma("vm:entry-point")
Future<void> onTaskFinishedCallback(TaskStatusUpdate statusUpdate) async {
  print('In onTaskFinishedCallback with status: ${statusUpdate.status}');
  if (statusUpdate.status == TaskStatus.complete &&
      statusUpdate.responseStatusCode == 200) {
    callbackCounter++;
  } else {
    print('Status not complete or code not 200: $statusUpdate');
    callbackCounter += 100; // to indicate error
  }
  print('In onTaskFinishedCallback. Callback counter is now $callbackCounter');
  _sendCounterToMainIsolate();
}

@pragma("vm:entry-point")
Future<Task?> onAuthCallbackNoChange(Task original) async {
  callbackCounter++;
  print('In onAuthCallbackNoChange. Callback counter is now $callbackCounter');
  _sendCounterToMainIsolate();
  return null;
}

@pragma("vm:entry-point")
Future<Task?> concurrentOnTaskStartCallback(Task original) async {
  await Future.delayed(const Duration(milliseconds: 300));
  callbackCounter++;
  print(
    'In concurrentOnTaskStartCallback for ${original.taskId}. '
    'Callback counter is now $callbackCounter',
  );
  _sendCounterToMainIsolate();
  return null;
}

@pragma("vm:entry-point")
Future<void> concurrentOnTaskFinishedCallback(
  TaskStatusUpdate statusUpdate,
) async {
  await Future.delayed(const Duration(milliseconds: 300));
  if (statusUpdate.status == TaskStatus.complete &&
      statusUpdate.responseStatusCode == 200) {
    callbackCounter++;
  } else {
    callbackCounter += 100;
  }
  print(
    'In concurrentOnTaskFinishedCallback for ${statusUpdate.task.taskId}. '
    'Callback counter is now $callbackCounter',
  );
  _sendCounterToMainIsolate();
}

@pragma("vm:entry-point")
Future<void> retryOnTaskFinishedCallback(TaskStatusUpdate statusUpdate) async {
  print('In retryOnTaskFinishedCallback with status: ${statusUpdate.status}');
  if (statusUpdate.status == TaskStatus.failed) {
    callbackCounter++;
  } else {
    callbackCounter += 100;
  }
  _sendCounterToMainIsolate();
}

@pragma("vm:entry-point")
Future<void> modifiedUrlOnTaskFinishedCallback(
  TaskStatusUpdate statusUpdate,
) async {
  print(
    'In modifiedUrlOnTaskFinishedCallback with url: ${statusUpdate.task.url}, '
    'status: ${statusUpdate.status}',
  );
  if (statusUpdate.status == TaskStatus.complete &&
      statusUpdate.task.url.contains('param1=changed')) {
    callbackCounter++;
  } else {
    callbackCounter += 100;
  }
  _sendCounterToMainIsolate();
}

void main() {
  setUp(() async {
    if (receivePort == null) {
      receivePort = ReceivePort();
      final sendPort = receivePort!.sendPort;
      IsolateNameServer.registerPortWithName(sendPort, 'callbackPort');
      print('Registered callbackPort');
      receivePort!.listen((value) {
        print('Main isolate received value $value');
        mainIsolateCallbackCounter = value as int;
        mainIsolateCallbackMessageCount++;
      });
    }
    mainIsolateCallbackCounterAtStartOfTest =
        (Platform.isAndroid || Platform.isIOS) ? mainIsolateCallbackCounter : 0;
    mainIsolateCallbackCounter = mainIsolateCallbackCounterAtStartOfTest;
    mainIsolateCallbackMessageCount = 0;
  });

  group('beforeTaskStartCallback', () {
    test(
      'no-change callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          filename: defaultFilename,
          options: TaskOptions(
            beforeTaskStart: beforeTaskStartCallbackNoChange,
          ),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final result = jsonDecode(await File(path).readAsString());
        expect(result['args']['param1'], equals('original'));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
        await File(path).delete();
      },
    );

    test(
      'cancel callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          filename: defaultFilename,
          options: TaskOptions(beforeTaskStart: beforeTaskStartCallbackCancel),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        final result = await FileDownloader().download(task);
        expect(result.status, equals(TaskStatus.canceled));
        expect(result.responseBody, equals('response'));
        expect(result.responseHeaders, equals({'header': 'value'}));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
        expect(File(path).existsSync(), isFalse);
      },
    );
  });

  group('onStartCallback', () {
    test(
      'no-change callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          filename: defaultFilename,
          options: TaskOptions(onTaskStart: onTaskStartCallbackNoChange),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final result = jsonDecode(await File(path).readAsString());
        expect(result['args']['param1'], equals('original'));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
        await File(path).delete();
      },
    );

    test(
      'url-change callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          filename: defaultFilename,
          options: TaskOptions(onTaskStart: onTaskStartCallbackUrlChange),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final result = jsonDecode(await File(path).readAsString());
        expect(result['args']['param1'], equals('changed'));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
        await File(path).delete();
      },
    );

    test(
      'header-change callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true'},
          headers: {'Original': 'header'},
          filename: defaultFilename,
          options: TaskOptions(onTaskStart: onTaskStartCallbackHeaderChange),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final result = jsonDecode(await File(path).readAsString());
        expect(result['headers']['Auth'], equals('newBearer'));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );

        await File(path).delete();
      },
    );
  });

  group('onFinishedCallback', () {
    test(
      'onFinishedCallback passes the appropriate status',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          filename: defaultFilename,
          options: TaskOptions(onTaskFinished: onTaskFinishedCallback),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final result = jsonDecode(await File(path).readAsString());
        expect(result['args']['param1'], equals('original'));
        await Future.delayed(const Duration(milliseconds: 100));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
        await File(path).delete();
      },
    );

    test(
      'onFinishedCallback after canceling beforeStartCallback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        // tests that onTaskFinished is also called when the task is canceled
        // via the beforeStartCallback
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          filename: defaultFilename,
          options: TaskOptions(
            beforeTaskStart: beforeTaskStartCallbackCancel,
            onTaskFinished: onTaskFinishedCallback,
          ),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        final result = await FileDownloader().download(task);
        expect(result.status, equals(TaskStatus.canceled));
        expect(result.responseBody, equals('response'));
        expect(result.responseHeaders, equals({'header': 'value'}));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
        expect(File(path).existsSync(), isFalse);
        await Future.delayed(const Duration(milliseconds: 100));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 101),
        );
      },
    );
  });

  group('DataTasks with callbacks', () {
    test(
      'beforeTaskStart callback cancel',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DataTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          options: TaskOptions(beforeTaskStart: beforeTaskStartCallbackCancel),
        );
        final result = await FileDownloader().transmit(task);
        expect(result.status, equals(TaskStatus.canceled));
        expect(result.responseBody, equals('response'));
        expect(result.responseHeaders, equals({'header': 'value'}));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
      },
    );

    test(
      'onTaskStart callback url change',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DataTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          options: TaskOptions(onTaskStart: onTaskStartCallbackUrlChange),
        );
        final result = await FileDownloader().transmit(task);
        expect(result.status, equals(TaskStatus.complete));
        final resultJson = jsonDecode(result.responseBody!);
        expect(resultJson['args']['param1'], equals('changed'));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
      },
    );

    test(
      'onTaskFinished callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DataTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          options: TaskOptions(onTaskFinished: onTaskFinishedCallback),
        );
        final result = await FileDownloader().transmit(task);
        expect(result.status, equals(TaskStatus.complete));
        final resultJson = jsonDecode(result.responseBody!);
        expect(resultJson['args']['param1'], equals('original'));
        await Future.delayed(const Duration(milliseconds: 100));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
      },
    );
  });

  group('onAuth callbacks', () {
    late Auth auth;

    setUp(() {
      auth = Auth(
        accessToken: 'initialAccessToken',
        accessQueryParams: {'auth': '{accessToken}'},
        accessHeaders: {'Authorization': 'Bearer {accessToken}'},
        refreshToken: 'initialRefreshToken',
        refreshHeaders: {
          'Authorization': 'Bearer {accessToken}',
          'Refresh': 'Bearer {refreshToken}',
        },
        refreshUrl: refreshTestUrl,
        accessTokenExpiryTime: DateTime.now().subtract(
          const Duration(seconds: 10),
        ), // expired token
      );
    });

    test(
      'refresh request',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final result = await http.post(
          Uri.parse(refreshTestUrl),
          headers: {'Auth': 'Bearer abcd', 'Content-type': 'application/json'},
          body: jsonEncode({'refresh_token': 'myRefreshToken'}),
        );
        final json = jsonDecode(result.body);
        expect(json['headers']['Auth'], equals('Bearer abcd'));
        expect(json['access_token'], equals('new_access_token'));
        expect(json['expires_in'], equals(3600));
        expect(json['post_body']['refresh_token'], equals('myRefreshToken'));
      },
    );

    test(
      'default handler with unexpired token -> no callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        // no callback makes no change to the original task, so only
        // the known arguments and headers should be present, as well as the
        // original auth argument and header (because no refresh took place)
        auth.onAuthCallback = onAuthCallbackNoChange;
        auth.accessTokenExpiryTime = DateTime.now().add(
          const Duration(minutes: 1),
        );
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true'},
          headers: {'H1': 'value1'},
          filename: defaultFilename,
          options: TaskOptions(auth: auth),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final resultAsString = await File(path).readAsString();
        print(resultAsString);
        final result = jsonDecode(resultAsString);
        expect(result['args']['json'], equals('true'));
        expect(result['args']['auth'], equals('initialAccessToken'));
        expect(result['headers']['H1'], equals('value1'));
        expect(
          result['headers']['Authorization'],
          equals('Bearer initialAccessToken'),
        );
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest),
        ); // no callback
        await File(path).delete();
      },
    );

    test(
      'default handler with null auth callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        // null auth callback makes no change to the original task, so only
        // the known arguments and headers should be present, as well as the
        // original auth argument and header (because no refresh took place)
        auth.onAuthCallback = onAuthCallbackNoChange; // returns null
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true'},
          headers: {'H1': 'value1'},
          filename: defaultFilename,
          options: TaskOptions(auth: auth),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final resultAsString = await File(path).readAsString();
        print(resultAsString);
        final result = jsonDecode(resultAsString);
        expect(result['args']['json'], equals('true'));
        expect(
          result['args']['auth'],
          equals('initialAccessToken'),
        ); // not added
        expect(result['headers']['H1'], equals('value1'));
        expect(
          result['headers']['Authorization'],
          equals('Bearer initialAccessToken'),
        );
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        ); // called once
        await File(path).delete();
      },
    );

    test(
      'default handler with refresh auth callback',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        // refresh auth callback changes the original task, so only
        // the known arguments and headers should be present, as well as the
        // original auth argument and header (because no refresh took place)
        auth.onAuthCallback = defaultOnAuth;
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true'},
          headers: {'H1': 'value1'},
          filename: defaultFilename,
          options: TaskOptions(auth: auth),
        );
        final path = join(
          (await getApplicationDocumentsDirectory()).path,
          task.filename,
        );
        expect(
          (await FileDownloader().download(task)).status,
          equals(TaskStatus.complete),
        );
        final resultAsString = await File(path).readAsString();
        print(resultAsString);
        final result = jsonDecode(resultAsString);
        expect(result['args']['json'], equals('true'));
        expect(result['args']['auth'], equals('new_access_token')); // not added
        expect(result['headers']['H1'], equals('value1'));
        expect(
          result['headers']['Authorization'],
          equals('Bearer new_access_token'),
        );
        await File(path).delete();
      },
    );
  });

  group('callbackDispatcher registration', () {
    test(
      'the callbackDispatcher is registered once',
      timeout: const Timeout(Duration(minutes: 2)),
      skip: !(Platform.isAndroid || Platform.isIOS),
      () async {
        Logger.root.level = Level.ALL;
        final messages = <String>[];
        final subscription = Logger.root.onRecord.listen(
          (record) => messages.add(record.message),
        );
        addTearDown(subscription.cancel);
        final tasks = [
          for (var n = 0; n < 3; n++)
            DownloadTask(
              url: getTestUrl,
              urlQueryParameters: {'json': 'true'},
              filename: 'callback_dispatcher_$n.txt',
              options: TaskOptions(
                beforeTaskStart: beforeTaskStartCallbackNoChange,
              ),
            ),
        ];
        expect(await FileDownloader().enqueueAll(tasks), everyElement(isTrue));
        expect(
          messages.where((m) => m == 'Could not register callbackDispatcher'),
          isEmpty,
        );
        // an earlier test may have registered it already
        expect(
          messages.where((m) => m.startsWith('Registered callbackDispatcher')),
          hasLength(lessThanOrEqualTo(1)),
        );
        while ((await FileDownloader().allTaskIds()).isNotEmpty) {
          await Future.delayed(const Duration(milliseconds: 500));
        }
        await Future.delayed(const Duration(milliseconds: 500));
        for (final task in tasks) {
          final file = File(await task.filePath());
          if (file.existsSync()) {
            file.deleteSync();
          }
        }
      },
    );
  });

  group('hardened callback behavior', () {
    test(
      'concurrent tasks with async onTaskStart and onTaskFinished complete cleanly',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final tasks = [
          for (var n = 0; n < 3; n++)
            DownloadTask(
              url: getTestUrl,
              urlQueryParameters: {'json': 'true', 'idx': '$n'},
              filename: 'concurrent_cb_$n.txt',
              options: TaskOptions(
                onTaskStart: concurrentOnTaskStartCallback,
                onTaskFinished: concurrentOnTaskFinishedCallback,
              ),
            ),
        ];
        final results = await Future.wait(
          tasks.map((t) => FileDownloader().download(t)),
        );
        expect(
          results.map((r) => r.status),
          everyElement(equals(TaskStatus.complete)),
        );
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (mainIsolateCallbackMessageCount < 6 &&
            DateTime.now().isBefore(deadline)) {
          await Future.delayed(const Duration(milliseconds: 100));
        }
        expect(mainIsolateCallbackMessageCount, equals(6));
        expect(
          mainIsolateCallbackCounter,
          lessThan(mainIsolateCallbackCounterAtStartOfTest + 100),
        );
        for (final task in tasks) {
          final file = File(await task.filePath());
          if (file.existsSync()) {
            file.deleteSync();
          }
        }
      },
    );

    test(
      'onTaskFinished is not called on intermediate failed retries',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: urlWithFailure,
          filename: 'retry_cb_fail.txt',
          retries: 1,
          options: TaskOptions(onTaskFinished: retryOnTaskFinishedCallback),
        );
        final result = await FileDownloader().download(task);
        expect(result.status, equals(TaskStatus.failed));
        await Future.delayed(const Duration(milliseconds: 400));
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 1),
        );
      },
    );

    test(
      'onTaskStart url modification is preserved in onTaskFinished',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final task = DownloadTask(
          url: getTestUrl,
          urlQueryParameters: {'json': 'true', 'param1': 'original'},
          filename: 'combined_cb.txt',
          options: TaskOptions(
            onTaskStart: onTaskStartCallbackUrlChange,
            onTaskFinished: modifiedUrlOnTaskFinishedCallback,
          ),
        );
        final result = await FileDownloader().download(task);
        expect(result.status, equals(TaskStatus.complete));
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (mainIsolateCallbackCounter <
                mainIsolateCallbackCounterAtStartOfTest + 2 &&
            DateTime.now().isBefore(deadline)) {
          await Future.delayed(const Duration(milliseconds: 100));
        }
        expect(
          mainIsolateCallbackCounter,
          equals(mainIsolateCallbackCounterAtStartOfTest + 2),
        );
        final file = File(await task.filePath());
        if (file.existsSync()) {
          file.deleteSync();
        }
      },
    );
  });
}
