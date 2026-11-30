import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeTaskQueue extends MemoryTaskQueue {
  bool nextEnqueueResult = true;
  Object? nextEnqueueError;
  final Map<String, bool> resultById = {};
  final Map<String, Object> errorById = {};
  final List<Task> enqueuedCalls = [];

  @override
  Future<bool> enqueue(Task task) async {
    enqueuedCalls.add(task);
    final err = errorById[task.taskId] ?? nextEnqueueError;
    if (err != null) {
      throw err;
    }
    return resultById[task.taskId] ?? nextEnqueueResult;
  }
}

void main() {
  test('C4: reset(group:) removes only tasks in the specified group', () async {
    final queue = _FakeTaskQueue()
      ..minInterval = Duration.zero
      ..maxConcurrent = 10;

    final taskA = DownloadTask(
      taskId: 'a1',
      url: 'https://example.com/a.bin',
      group: 'A',
    );
    final taskB = DownloadTask(
      taskId: 'b1',
      url: 'https://example.com/b.bin',
      group: 'B',
    );

    queue.add(taskA);
    queue.add(taskB);
    await pumpEventQueue();

    expect(queue.enqueued, containsAll([taskA, taskB]));
    expect(queue.numActive, equals(2));
    expect(queue.numActiveWithGroup('A'), equals(1));
    expect(queue.numActiveWithGroup('B'), equals(1));

    queue.reset(group: 'A');

    expect(queue.enqueued, isNot(contains(taskA)));
    expect(queue.enqueued, contains(taskB));
    expect(queue.numActive, equals(1));
    expect(queue.numActiveWithGroup('A'), equals(0));
    expect(queue.numActiveWithGroup('B'), equals(1));
  });

  test('H11: failed or throwing enqueue rolls back counts and unblocks queue; getNextTask guards hostName', () async {
    final queue = _FakeTaskQueue()
      ..minInterval = Duration.zero
      ..maxConcurrent = 1;

    final errors = <Task>[];
    final sub = queue.enqueueErrors.listen(errors.add);

    final failTask = DownloadTask(
      taskId: 'fail_enqueue',
      url: 'https://example.com/fail.bin',
      group: 'G',
    );
    final throwTask = DownloadTask(
      taskId: 'throw_enqueue',
      url: 'https://example.com/throw.bin',
      group: 'G',
    );
    final badHostTask = DownloadTask(
      taskId: 'bad_host',
      url: 'https://[::1/bad',
      group: 'G',
    );
    final goodTask = DownloadTask(
      taskId: 'good_task',
      url: 'https://example.com/good.bin',
      group: 'G',
    );

    queue.resultById['fail_enqueue'] = false;
    queue.errorById['throw_enqueue'] = StateError('boom');

    queue.addAll([failTask, throwTask, badHostTask, goodTask]);
    await pumpEventQueue();
    await Future.delayed(const Duration(milliseconds: 50));

    // Only badHostTask remains active; failTask and throwTask rolled back counts
    // and badHostTask's invalid URL didn't crash getNextTask
    expect(
      errors.map((t) => t.taskId),
      containsAll(['fail_enqueue', 'throw_enqueue']),
    );
    expect(queue.enqueued.map((t) => t.taskId), equals(['bad_host']));
    expect(queue.numActiveWithGroup('G'), equals(1));

    // Finishing badHostTask advances goodTask
    queue.taskFinished(badHostTask);
    await pumpEventQueue();
    await Future.delayed(const Duration(milliseconds: 50));
    expect(queue.enqueued.map((t) => t.taskId), equals(['good_task']));
    expect(queue.numActiveWithGroup('G'), equals(1));
    expect(queue.numActiveWithHostname('example.com'), equals(1));

    await sub.cancel();
  });
}
