import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/callback_task.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';

Completer<void>? _activeCallbackGate;
Completer<void>? _callbackEntered;

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _completingCallback(
  LogicalTaskContext context,
) async {
  _callbackEntered?.complete();
  if (_activeCallbackGate != null) {
    await _activeCallbackGate!.future;
  }
  context.state['seenValue'] = CallbackTask.dataOf(context)['key'];
  return null;
}

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _customBodyCallback(
  LogicalTaskContext context,
) async {
  final data = CallbackTask.dataOf(context);
  return TaskStatusUpdate(
    context.task,
    TaskStatus.complete,
    null,
    'result:${data['input']}',
    const {'x-callback': 'true'},
    200,
    'text/plain',
    'utf-8',
  );
}

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _failingResultCallback(
  LogicalTaskContext context,
) async => TaskStatusUpdate(
  context.task,
  TaskStatus.failed,
  TaskException('Callback rejected task'),
);

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _throwingCallback(LogicalTaskContext context) async {
  throw StateError('Boom inside callback');
}

@pragma('vm:entry-point')
Future<TaskStatusUpdate?> _nonFinalCallback(LogicalTaskContext context) async =>
    TaskStatusUpdate(context.task, TaskStatus.running);

void main() {
  group('CallbackTask', () {
    test('creation, data extraction, and JSON round-trip', () {
      final targetTime = DateTime.utc(2027, 1, 2, 3, 4, 5);
      final task = CallbackTask.create(
        callback: _completingCallback,
        earliestStartTime: targetTime,
        data: const {'key': 'value', 'count': 42},
        taskId: 'cb-json-1',
        metaData: 'meta',
      );
      expect(task.protocol, callbackProtocol);
      expect(task.data, {'key': 'value', 'count': 42});
      expect(task.options?.earliestStartTime, targetTime);

      final decoded = Task.createFromJson(task.toJson());
      expect(decoded, isA<LogicalTask>());
      final logical = decoded as LogicalTask;
      expect(logical.protocol, callbackProtocol);
      expect(CallbackTask(logical).data, {'key': 'value', 'count': 42});
      expect(logical.options?.earliestStartTime, targetTime);
    });

    test('rejects non-top-level closures in debug mode', () {
      Future<TaskStatusUpdate?> localClosure(LogicalTaskContext ctx) async =>
          null;
      expect(
        () => CallbackTask.create(callback: localClosure),
        throwsA(isA<AssertionError>()),
      );
    });
  });

  group('CallbackLogicalTaskHandler via LogicalTaskCoordinator', () {
    late Directory tempSupportDir;
    late LogicalTaskCoordinator coordinator;
    late List<TaskStatusUpdate> statusUpdates;
    late List<TaskProgressUpdate> progressUpdates;

    setUp(() async {
      tempSupportDir = await Directory.systemTemp.createTemp('cb_task_test_');
      statusUpdates = [];
      progressUpdates = [];
      coordinator = LogicalTaskCoordinator(
        enqueueSubTask: (_, {resumeData}) async => true,
        pauseSubTask: (_) async => false,
        cancelSubTasks: (_) async => true,
        emitStatusUpdate: statusUpdates.add,
        emitProgressUpdate: progressUpdates.add,
        emitCanResume: (_, _) {},
        baseDirectoriesProvider: () async => {
          BaseDirectory.applicationSupport.index.toString():
              tempSupportDir.path,
        },
      );
      coordinator.registerHandler(
        callbackProtocol,
        callbackLogicalTaskHandlerFactory,
      );
    });

    tearDown(() async {
      _activeCallbackGate = null;
      _callbackEntered = null;
      coordinator.clear();
      if (await tempSupportDir.exists()) {
        await tempSupportDir.delete(recursive: true);
      }
    });

    test(
      'emits running before callback completes and completes on null',
      () async {
        _callbackEntered = Completer<void>();
        _activeCallbackGate = Completer<void>();

        final task = CallbackTask.create(
          callback: _completingCallback,
          data: const {'key': 'hello'},
          taskId: 'cb-running-test',
        );
        final enqueueFuture = coordinator.enqueue(task);
        await _callbackEntered!.future;

        expect(statusUpdates.map((u) => u.status).toList(), [
          TaskStatus.enqueued,
          TaskStatus.running,
        ]);

        _activeCallbackGate!.complete();
        expect(await enqueueFuture, isTrue);

        expect(statusUpdates.map((u) => u.status).toList(), [
          TaskStatus.enqueued,
          TaskStatus.running,
          TaskStatus.complete,
        ]);
        expect(progressUpdates.last.progress, 1.0);
        expect(coordinator.allTasks(), isEmpty);
      },
    );

    test('propagates custom TaskStatusUpdate on completion', () async {
      final task = CallbackTask.create(
        callback: _customBodyCallback,
        data: const {'input': 'abc'},
        taskId: 'cb-custom-complete',
      );
      await coordinator.enqueue(task);

      expect(statusUpdates.map((u) => u.status).toList(), [
        TaskStatus.enqueued,
        TaskStatus.running,
        TaskStatus.complete,
      ]);
      expect(statusUpdates.last.responseBody, 'result:abc');
      expect(statusUpdates.last.responseHeaders, {'x-callback': 'true'});
      expect(statusUpdates.last.responseStatusCode, 200);
    });

    test(
      'fails cleanly on returned failure, thrown error, or non-final status',
      () async {
        final failTask = CallbackTask.create(
          callback: _failingResultCallback,
          taskId: 'cb-fail-return',
        );
        await coordinator.enqueue(failTask);
        expect(statusUpdates.last.status, TaskStatus.failed);
        expect(
          statusUpdates.last.exception?.description,
          'Callback rejected task',
        );

        statusUpdates.clear();
        final throwTask = CallbackTask.create(
          callback: _throwingCallback,
          taskId: 'cb-throw',
        );
        await coordinator.enqueue(throwTask);
        expect(statusUpdates.last.status, TaskStatus.failed);
        expect(
          statusUpdates.last.exception?.description,
          contains('Boom inside callback'),
        );

        statusUpdates.clear();
        final nonFinalTask = CallbackTask.create(
          callback: _nonFinalCallback,
          taskId: 'cb-non-final',
        );
        await coordinator.enqueue(nonFinalTask);
        expect(statusUpdates.last.status, TaskStatus.failed);
        expect(
          statusUpdates.last.exception?.description,
          contains('non-final status'),
        );
      },
    );
  });
}
