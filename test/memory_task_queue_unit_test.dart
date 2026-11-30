import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeTaskQueue extends MemoryTaskQueue {
  bool nextEnqueueResult = true;
  Object? nextEnqueueError;
  final List<Task> enqueuedCalls = [];

  @override
  Future<bool> enqueue(Task task) async {
    enqueuedCalls.add(task);
    if (nextEnqueueError != null) {
      throw nextEnqueueError!;
    }
    return nextEnqueueResult;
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
}
