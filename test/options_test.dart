import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';

@pragma("vm:entry-point")
Future<Task?> onTaskStartFunction(Task original) async => original;

@pragma("vm:entry-point")
Future<void> onTaskFinishedCallback(TaskStatusUpdate statusUpdate) async {}

@pragma("vm:entry-point")
Future<TaskStatusUpdate?> beforeTaskStartCallback(Task task) async =>
    TaskStatusUpdate(task, TaskStatus.enqueued);

void main() {
  test('onTaskStartCallback', () async {
    final options = TaskOptions(onTaskStart: onTaskStartFunction);
    expect(options.onTaskStartCallBack, isNotNull);
    expect(options.onTaskStartCallBack, equals(onTaskStartFunction));
    final task = DownloadTask(url: 'https://google.com');
    final result = await options.onTaskStartCallBack?.call(task);
    expect(result, equals(task));
  });

  test('onTaskFinishedCallback', () async {
    final options = TaskOptions(onTaskFinished: onTaskFinishedCallback);
    expect(options.onTaskFinishedCallBack, isNotNull);
    expect(options.onTaskFinishedCallBack, equals(onTaskFinishedCallback));
    final task = DownloadTask(url: 'https://google.com');
    final statusUpdate = TaskStatusUpdate(task, TaskStatus.complete);
    await options.onTaskFinishedCallBack?.call(statusUpdate);
  });

  test('beforeTaskStartCallback', () async {
    final options = TaskOptions(beforeTaskStart: beforeTaskStartCallback);
    expect(options.beforeTaskStartCallBack, isNotNull);
    expect(options.beforeTaskStartCallBack, equals(beforeTaskStartCallback));
    final task = DownloadTask(url: 'https://google.com');
    final statusUpdate = await options.beforeTaskStartCallBack?.call(task);
    expect(statusUpdate?.task, equals(task));
    expect(statusUpdate?.status, equals(TaskStatus.enqueued));
  });

  test('stale or invalid callback handles return null without throwing', () {
    final options = TaskOptions.fromJson({
      'beforeTaskStartRawHandle': 999999999,
      'onTaskStartRawHandle': 999999998,
      'onTaskFinishedRawHandle': 999999997,
      'auth': {'onAuthRawHandle': 999999996},
    });
    expect(options.hasCallback, isTrue);
    expect(options.beforeTaskStartCallBack, isNull);
    expect(options.onTaskStartCallBack, isNull);
    expect(options.onTaskFinishedCallBack, isNull);
    expect(options.auth?.hasOnAuthCallback, isTrue);
    expect(options.auth?.onAuthCallback, isNull);
  });

  test('Auth rejects non-top-level onAuth closures in debug mode', () {
    Future<Task?> localClosure(Task t) async => t;
    expect(() => Auth(onAuth: localClosure), throwsA(isA<AssertionError>()));
    final auth = Auth();
    expect(
      () => auth.onAuthCallback = localClosure,
      throwsA(isA<AssertionError>()),
    );
  });

  test('earliestStartTime JSON round-trip and copyWith', () {
    final bare = TaskOptions();
    expect(bare.earliestStartTime, isNull);
    expect(bare.toJson().containsKey('earliestStartTime'), isFalse);

    final localTime = DateTime(2027, 3, 15, 14, 30, 45, 123);
    final withSchedule = TaskOptions(earliestStartTime: localTime);
    expect(withSchedule.earliestStartTime, equals(localTime.toUtc()));
    expect(withSchedule.earliestStartTime!.isUtc, isTrue);

    final json = withSchedule.toJson();
    expect(
      json['earliestStartTime'],
      equals(localTime.toUtc().millisecondsSinceEpoch),
    );

    final decoded = TaskOptions.fromJson(json);
    expect(decoded.earliestStartTime, equals(localTime.toUtc()));
    expect(decoded.earliestStartTime!.isUtc, isTrue);

    final nextTime = DateTime.utc(2027, 4, 1, 8, 0, 0);
    final updated = decoded.copyWith(earliestStartTime: nextTime);
    expect(updated.earliestStartTime, equals(nextTime));

    final cleared = updated.copyWith(clearEarliestStartTime: true);
    expect(cleared.earliestStartTime, isNull);
  });

  test(
    'startAfterTaskIds and startAfterRequires serialization and validation',
    () {
      final options = TaskOptions(
        startAfterTaskIds: ['taskA', 'taskB', 'taskA', ''],
        startAfterRequires: TaskStatus.complete,
      );
      expect(options.startAfterTaskIds, equals(['taskA', 'taskB']));
      expect(options.startAfterRequires, equals(TaskStatus.complete));

      final jsonMap = options.toJson();
      expect(jsonMap['startAfterTaskIds'], equals(['taskA', 'taskB']));
      expect(jsonMap['startAfterRequires'], equals(TaskStatus.complete.index));

      final decoded = TaskOptions.fromJson(jsonMap);
      expect(decoded.startAfterTaskIds, equals(['taskA', 'taskB']));
      expect(decoded.startAfterRequires, equals(TaskStatus.complete));

      final emptyNormalized = TaskOptions(startAfterTaskIds: ['', '']);
      expect(emptyNormalized.startAfterTaskIds, isNull);

      final updated = decoded.copyWith(
        startAfterTaskIds: ['taskC'],
        startAfterRequires: TaskStatus.failed,
      );
      expect(updated.startAfterTaskIds, equals(['taskC']));
      expect(updated.startAfterRequires, equals(TaskStatus.failed));

      final clearedIds = updated.copyWith(clearStartAfterTaskIds: true);
      expect(clearedIds.startAfterTaskIds, isNull);
      expect(clearedIds.startAfterRequires, equals(TaskStatus.failed));

      final clearedBoth = clearedIds.copyWith(clearStartAfterRequires: true);
      expect(clearedBoth.startAfterTaskIds, isNull);
      expect(clearedBoth.startAfterRequires, isNull);

      expect(
        () => TaskOptions(startAfterRequires: TaskStatus.running),
        throwsArgumentError,
      );
      expect(
        () => TaskOptions(startAfterRequires: TaskStatus.enqueued),
        throwsArgumentError,
      );
      expect(
        () => TaskOptions(startAfterRequires: TaskStatus.paused),
        throwsArgumentError,
      );
      expect(
        () => updated.copyWith(startAfterRequires: TaskStatus.waitingToRetry),
        throwsArgumentError,
      );
    },
  );
}
