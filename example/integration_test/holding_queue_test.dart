// ignore_for_file: avoid_print, empty_catches

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' hide equals;
import 'package:path_provider/path_provider.dart';

import 'test_utils.dart';

void main() {
  setUp(defaultSetup);

  tearDown(defaultTearDown);

  group('HoldingQueue', () {
    testWidgets(
      'multiple maxConcurrent combinations',
      timeout: const Timeout(Duration(minutes: 4)),
      (widgetTester) async {
        final start = DateTime.now();
        var concurrent = 0;
        var maxActual = 0;
        var finished = 0;

        // same callback used for group 0 and group 1
        void callBack(TaskStatusUpdate update) {
          if (update.status == TaskStatus.running) {
            concurrent++;
            print(
              'Started ${update.task.taskId} in group ${update.task.group}, $concurrent concurrent',
            );
            maxActual = max(concurrent, maxActual);
          }
          if (update.status == TaskStatus.complete) {
            concurrent--;
            finished++;
            print('Finished ${update.task.taskId}, $concurrent concurrent');
          }
        }

        FileDownloader().registerCallbacks(
          group: 'group 0',
          taskStatusCallback: callBack,
        );
        FileDownloader().registerCallbacks(
          group: 'group 1',
          taskStatusCallback: callBack,
        );
        addTearDown(() async {
          await FileDownloader().reset(group: 'group 0');
          await FileDownloader().reset(group: 'group 1');
        });

        // test function: enqueues 10 times the same file from the same host, but
        // with alternating group "group 0" and "group 1", watches the concurrency
        // count and then waits for all downloads to complete
        Future<void> runTest() async {
          for (var n = 0; n < 10; n++) {
            final downloadTask = DownloadTask(
              url: urlWithContentLength,
              group: 'group ${n % 2}',
              priority: Random().nextInt(9),
            );
            print(
              'Enqueuing ${downloadTask.taskId} with priority ${downloadTask.priority}',
            );
            FileDownloader().enqueue(downloadTask);
          }
          while (finished < 10) {
            await Future.delayed(const Duration(milliseconds: 100));
          }
          print(
            'Completed in ${DateTime.now().difference(start)} and maxActual=$maxActual',
          );
          finished = 0;
        }

        // baseline, unrestricted
        await runTest();
        expect(maxActual, greaterThan(3));
        // configure for maxConcurrent
        maxActual = 0;
        expect(
          (await FileDownloader().configure(
            globalConfig: (Config.holdingQueue, (3, null, null)),
          )).toString(),
          equals('[(holdingQueue, )]'),
        );
        await runTest();
        expect(maxActual, lessThan(4));
        // configure for maxConcurrentByHost
        maxActual = 0;
        expect(
          (await FileDownloader().configure(
            globalConfig: (Config.holdingQueue, (null, 3, null)),
          )).toString(),
          equals('[(holdingQueue, )]'),
        );
        await runTest();
        expect(maxActual, lessThan(4));
        // configure for maxConcurrentByGroup. There are two groups, so now we can
        // get up to 6 maxConcurrent (3 for each group)
        maxActual = 0;
        expect(
          (await FileDownloader().configure(
            globalConfig: (Config.holdingQueue, (null, null, 3)),
          )).toString(),
          equals('[(holdingQueue, )]'),
        );
        await runTest();
        expect(maxActual, greaterThan(3));
        expect(maxActual, lessThan(7));
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue allTaskIds and allTasks',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        expect(
          (await FileDownloader().configure(
            globalConfig: (Config.holdingQueue, (1, null, null)),
          )).toString(),
          equals('[(holdingQueue, )]'),
        );
        final taskIds = <String>[];
        for (var n = 0; n < 10; n++) {
          final downloadTask = DownloadTask(url: urlWithContentLength);
          taskIds.add(downloadTask.taskId);
          print('Enqueuing ${downloadTask.taskId}');
          FileDownloader().enqueue(downloadTask);
        }
        await Future.delayed(const Duration(milliseconds: 100));
        expect((await FileDownloader().allTaskIds()).length, equals(10));
        expect((await FileDownloader().allTasks()).length, equals(10));
        expect(
          await FileDownloader().allTaskIds(group: 'non-existent'),
          isEmpty,
        );
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue cancel tasks',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        // wait for all tasks to finish (there is often carry-over from the
        // preceding test)
        await waitForTasksToClear();
        expect(
          (await FileDownloader().configure(
            globalConfig: (Config.holdingQueue, (1, null, null)),
          )).toString(),
          equals('[(holdingQueue, )]'),
        );
        var cancelCount = 0;
        var completeCount = 0;
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.status == TaskStatus.canceled) cancelCount++;
            if (update.status == TaskStatus.complete) completeCount++;
          },
        );
        final taskIds = <String>[];
        for (var n = 0; n < 10; n++) {
          final downloadTask = DownloadTask(url: urlWithContentLength);
          taskIds.add(downloadTask.taskId);
          print('Enqueuing ${downloadTask.taskId}');
          FileDownloader().enqueue(downloadTask);
        }
        await Future.delayed(const Duration(milliseconds: 200));
        expect(await FileDownloader().cancelTasksWithIds(taskIds), isTrue);
        await Future.delayed(const Duration(milliseconds: 1500));
        expect(await FileDownloader().allTaskIds(), isEmpty);
        expect(cancelCount, greaterThan(2));
        expect(cancelCount + completeCount, equals(10));
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue enqueue',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await waitForTasksToClear();
        expect(
          (await FileDownloader().configure(
            globalConfig: (Config.holdingQueue, (1, null, null)),
          )).toString(),
          equals('[(holdingQueue, )]'),
        );
        var enqueueCount = 0;
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.status == TaskStatus.enqueued) enqueueCount++;
          },
        );
        for (var n = 0; n < 10; n++) {
          final downloadTask = DownloadTask(url: urlWithContentLength);
          await FileDownloader().enqueue(downloadTask);
        }
        await Future.delayed(const Duration(seconds: 2));
        expect(enqueueCount, equals(10));
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue emits enqueued strictly before running or complete',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await waitForTasksToClear();
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (2, null, null)),
        );
        final history = <String, List<TaskStatus>>{};
        final done = Completer<void>();
        const count = 10;
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            final list = history.putIfAbsent(update.task.taskId, () => []);
            list.add(update.status);
            if (history.length == count &&
                history.values.every((l) => l.last == TaskStatus.complete) &&
                !done.isCompleted) {
              done.complete();
            }
          },
        );
        for (var i = 0; i < count; i++) {
          expect(
            await FileDownloader().enqueue(
              DownloadTask(url: urlWithoutContentLength),
            ),
            isTrue,
          );
        }
        await done.future.timeout(const Duration(seconds: 45));
        for (final entry in history.entries) {
          expect(
            entry.value.first,
            equals(TaskStatus.enqueued),
            reason: 'Task ${entry.key} received ${entry.value}',
          );
          expect(
            entry.value.where((s) => s == TaskStatus.enqueued).length,
            equals(1),
            reason: 'Duplicate enqueued for ${entry.key}: ${entry.value}',
          );
        }
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue pause and resume of a held task',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await waitForTasksToClear();
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (1, null, null)),
        );
        final task1 = DownloadTask(
          url: urlWithLongContentLength,
          allowPause: true,
        );
        final task2 = DownloadTask(url: urlWithContentLength, allowPause: true);
        final task1Running = Completer<void>();
        final task2Paused = Completer<void>();
        final task2Completed = Completer<void>();
        var task2StartedWhilePaused = false;
        var expectTask2Stopped = false;
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.task.taskId == task1.taskId &&
                update.status == TaskStatus.running &&
                !task1Running.isCompleted) {
              task1Running.complete();
            }
            if (update.task.taskId == task2.taskId) {
              if (update.status == TaskStatus.running && expectTask2Stopped) {
                task2StartedWhilePaused = true;
              }
              if (update.status == TaskStatus.paused &&
                  !task2Paused.isCompleted) {
                task2Paused.complete();
              }
              if (update.status == TaskStatus.complete &&
                  !task2Completed.isCompleted) {
                task2Completed.complete();
              }
            }
          },
        );
        expect(await FileDownloader().enqueue(task1), isTrue);
        await task1Running.future.timeout(const Duration(seconds: 20));
        expect(await FileDownloader().enqueue(task2), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 250));

        expectTask2Stopped = true;
        expect(await FileDownloader().pause(task2), isTrue);
        await task2Paused.future.timeout(const Duration(seconds: 10));

        // Canceling task1 must NOT cause the paused task2 to start
        await FileDownloader().cancelTaskWithId(task1.taskId);
        await Future<void>.delayed(const Duration(seconds: 1));
        expect(task2StartedWhilePaused, isFalse);

        // Resuming task2 completes it cleanly
        expectTask2Stopped = false;
        expect(await FileDownloader().resume(task2), isTrue);
        await task2Completed.future.timeout(const Duration(seconds: 30));
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue raising maxConcurrent immediately advances held tasks',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await waitForTasksToClear();
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (1, null, null)),
        );
        final runningIds = <String>{};
        var maxRunning = 0;
        final task1Running = Completer<void>();
        final threeRunning = Completer<void>();
        final allDone = Completer<void>();
        var completed = 0;
        final tasks = List.generate(
          4,
          (_) => DownloadTask(url: urlWithLongContentLength),
        );
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.status == TaskStatus.running) {
              runningIds.add(update.task.taskId);
              maxRunning = max(maxRunning, runningIds.length);
              if (!task1Running.isCompleted) {
                task1Running.complete();
              }
              if (runningIds.length >= 3 && !threeRunning.isCompleted) {
                threeRunning.complete();
              }
            } else if (update.status.isFinalState) {
              runningIds.remove(update.task.taskId);
              if (update.status == TaskStatus.complete) {
                completed++;
                if (completed == tasks.length && !allDone.isCompleted) {
                  allDone.complete();
                }
              }
            }
          },
        );

        await FileDownloader().enqueue(tasks.first);
        await task1Running.future.timeout(const Duration(seconds: 20));
        for (final t in tasks.skip(1)) {
          await FileDownloader().enqueue(t);
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(maxRunning, equals(1));

        // Raise limit while task 0 is still mid-download; waiting tasks must
        // start promptly (< 3s, not waiting 10s for task 0 or watchdog timer)
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (4, null, null)),
        );
        await threeRunning.future.timeout(const Duration(seconds: 3));
        expect(maxRunning, greaterThanOrEqualTo(3));

        await FileDownloader().cancelTasksWithIds(
          tasks.map((t) => t.taskId).toList(),
        );
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue deactivating flushes remaining held tasks',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await waitForTasksToClear();
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (1, null, null)),
        );
        var completed = 0;
        final firstRunning = Completer<void>();
        final allCompleted = Completer<void>();
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.status == TaskStatus.running &&
                !firstRunning.isCompleted) {
              firstRunning.complete();
            }
            if (update.status == TaskStatus.complete) {
              completed++;
              if (completed == 4 && !allCompleted.isCompleted) {
                allCompleted.complete();
              }
            }
          },
        );
        for (var i = 0; i < 4; i++) {
          await FileDownloader().enqueue(
            DownloadTask(url: urlWithContentLength),
          );
        }
        await firstRunning.future.timeout(const Duration(seconds: 20));
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, false),
        );
        await allCompleted.future.timeout(const Duration(seconds: 45));
        expect(completed, equals(4));
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue cancel then re-enqueue same taskId emits enqueued',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await waitForTasksToClear();
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (1, null, null)),
        );
        final blocker = DownloadTask(url: urlWithLongContentLength);
        const reusedId = 'hq_reuse_id';
        final heldTask = DownloadTask(
          taskId: reusedId,
          url: urlWithContentLength,
        );
        final blockerRunning = Completer<void>();
        final heldCanceled = Completer<void>();
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.task.taskId == blocker.taskId &&
                update.status == TaskStatus.running &&
                !blockerRunning.isCompleted) {
              blockerRunning.complete();
            }
            if (update.task.taskId == reusedId &&
                update.status == TaskStatus.canceled &&
                !heldCanceled.isCompleted) {
              heldCanceled.complete();
            }
          },
        );

        await FileDownloader().enqueue(blocker);
        await blockerRunning.future.timeout(const Duration(seconds: 20));
        await FileDownloader().enqueue(heldTask);
        await Future<void>.delayed(const Duration(milliseconds: 200));

        await FileDownloader().cancelTasksWithIds([reusedId, blocker.taskId]);
        await heldCanceled.future.timeout(const Duration(seconds: 10));
        await waitForTasksToClear();

        // Now disable HoldingQueue and re-enqueue with the exact same taskId
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, false),
        );
        var enqueuedCount = 0;
        final done = Completer<void>();
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.task.taskId == reusedId) {
              if (update.status == TaskStatus.enqueued) {
                enqueuedCount++;
              }
              if (update.status == TaskStatus.complete && !done.isCompleted) {
                done.complete();
              }
            }
          },
        );
        expect(
          await FileDownloader().enqueue(
            DownloadTask(taskId: reusedId, url: urlWithoutContentLength),
          ),
          isTrue,
        );
        await done.future.timeout(const Duration(seconds: 20));
        expect(enqueuedCount, equals(1));
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue deduplicates duplicate taskId while held',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        await waitForTasksToClear();
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (1, null, null)),
        );
        final blocker = DownloadTask(url: urlWithLongContentLength);
        final blockerRunning = Completer<void>();
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.task.taskId == blocker.taskId &&
                update.status == TaskStatus.running &&
                !blockerRunning.isCompleted) {
              blockerRunning.complete();
            }
          },
        );
        await FileDownloader().enqueue(blocker);
        await blockerRunning.future.timeout(const Duration(seconds: 20));

        const dupId = 'hq_dup_id';
        await FileDownloader().enqueue(
          DownloadTask(taskId: dupId, url: urlWithContentLength, priority: 5),
        );
        await FileDownloader().enqueue(
          DownloadTask(taskId: dupId, url: urlWithContentLength, priority: 2),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));

        final ids = await FileDownloader().allTaskIds();
        final tasks = await FileDownloader().allTasks();
        expect(ids.where((id) => id == dupId).length, equals(1));
        expect(tasks.where((t) => t.taskId == dupId).length, equals(1));
        expect(ids.length, equals(2));

        await FileDownloader().cancelTasksWithIds([dupId, blocker.taskId]);
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue enforces priority order and handles large batch (500 tasks)',
      timeout: const Timeout(Duration(minutes: 4)),
      () async {
        await waitForTasksToClear();
        // Part 1: Priority ordering while held
        await FileDownloader().configure(
          globalConfig: (Config.holdingQueue, (1, null, null)),
        );
        final blocker = DownloadTask(
          url: urlWithLongContentLength,
          priority: 0,
        );
        final low = DownloadTask(url: urlWithoutContentLength, priority: 9);
        final mid = DownloadTask(url: urlWithoutContentLength, priority: 5);
        final high = DownloadTask(url: urlWithoutContentLength, priority: 1);
        final startedOrder = <String>[];
        final blockerRunning = Completer<void>();
        final orderedDone = Completer<void>();
        var finishedCount = 0;

        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.status == TaskStatus.running) {
              if (update.task.taskId == blocker.taskId) {
                if (!blockerRunning.isCompleted) {
                  blockerRunning.complete();
                }
              } else {
                startedOrder.add(update.task.taskId);
              }
            } else if (update.status == TaskStatus.complete &&
                update.task.taskId != blocker.taskId) {
              finishedCount++;
              if (finishedCount == 3 && !orderedDone.isCompleted) {
                orderedDone.complete();
              }
            }
          },
        );
        await FileDownloader().enqueue(blocker);
        await blockerRunning.future.timeout(const Duration(seconds: 20));
        await FileDownloader().enqueue(low);
        await FileDownloader().enqueue(mid);
        await FileDownloader().enqueue(high);
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await FileDownloader().cancelTaskWithId(blocker.taskId);
        await orderedDone.future.timeout(const Duration(seconds: 30));
        expect(startedOrder, equals([high.taskId, mid.taskId, low.taskId]));
        await waitForTasksToClear();

        // Part 2: Large batch (500 tasks)
        final blocker2 = DownloadTask(
          url: urlWithLongContentLength,
          priority: 0,
        );
        final blocker2Running = Completer<void>();
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.task.taskId == blocker2.taskId &&
                update.status == TaskStatus.running &&
                !blocker2Running.isCompleted) {
              blocker2Running.complete();
            }
          },
        );
        await FileDownloader().enqueue(blocker2);
        await blocker2Running.future.timeout(const Duration(seconds: 20));

        final batch = List.generate(
          500,
          (i) => DownloadTask(url: urlWithContentLength, priority: 1 + (i % 9)),
        );
        final enqueueResults = await FileDownloader().enqueueAll(batch);
        expect(enqueueResults.every((ok) => ok), isTrue);
        expect((await FileDownloader().allTaskIds()).length, equals(501));

        final canceled = await FileDownloader().reset();
        expect(canceled, greaterThanOrEqualTo(500));
        await waitForTasksToClear();
      },
    );

    test(
      'holdingQueue respects maxConcurrent across requireWiFi changes',
      timeout: const Timeout(Duration(minutes: 5)),
      skip: !(Platform.isAndroid || Platform.isIOS),
      () async {
        // the test server holds each upload's response for 15s, and counts it
        // as in flight only while the client stays connected
        const stallFilename = 'holding_queue_stall.bin';
        final stallFile = File(
          join((await getApplicationDocumentsDirectory()).path, stallFilename),
        )..writeAsBytesSync(List<int>.filled(300 * 1024, 65));
        addTearDown(stallFile.deleteSync);
        await expectHoldingQueueCapAcrossRequireWiFiChanges(
          () => UploadTask(
            url: uploadHoldTestUrl,
            filename: stallFilename,
            post: 'binary',
          ),
          alsoRestartUploads: true,
        );
      },
    );

    test(
      'holdingQueue respects maxConcurrent when running downloads are rescheduled',
      timeout: const Timeout(Duration(minutes: 6)),
      skip: !(Platform.isAndroid || Platform.isIOS),
      () => expectHoldingQueueCapAcrossRequireWiFiChanges(
        () => DownloadTask(url: urlWithLongContentLength, allowPause: true),
      ),
    );
  });
}

Future<void> waitForTasksToClear() async {
  while ((await FileDownloader().allTaskIds()).isNotEmpty) {
    print('Waiting to clear all tasks');
    await Future.delayed(const Duration(seconds: 1));
  }
}

/// Expects the holdingQueue limit to hold while the requireWiFi requirement
/// flips for all tasks, and the queue to drain afterwards
Future<void> expectHoldingQueueCapAcrossRequireWiFiChanges(
  Task Function() createTask, {
  bool alsoRestartUploads = false,
  Duration drainTimeout = const Duration(minutes: 4),
}) async {
  await waitForTasksToClear();
  const maxConcurrent = 3;
  const numTasks = 12;
  expect(
    (await FileDownloader().configure(
      globalConfig: (Config.holdingQueue, (maxConcurrent, null, null)),
    )).toString(),
    equals('[(holdingQueue, )]'),
  );
  // every status in arrival order, with whether it came after the flips
  final statuses = <(String, TaskStatus, bool)>[];
  var flipsDone = false;
  final latestStatus = <String, TaskStatus>{};
  final drained = Completer<void>();
  FileDownloader().registerCallbacks(
    taskStatusCallback: (update) {
      statuses.add((update.task.taskId, update.status, flipsDone));
      latestStatus[update.task.taskId] = update.status;
      // a restarted upload's old run reports its own final status
      if (latestStatus.length == numTasks &&
          latestStatus.values.every((s) => s == TaskStatus.complete) &&
          !drained.isCompleted) {
        drained.complete();
      }
    },
  );
  await _maxUploadsAtServer(); // resets the test server's maximum
  for (var n = 0; n < numTasks; n++) {
    await FileDownloader().enqueue(createTask());
  }
  await Future.delayed(const Duration(seconds: 3));
  final (maxRunningBeforeFlips, _) = _maxRunning(statuses);
  expect(
    maxRunningBeforeFlips,
    greaterThan(0),
    reason: 'no task reported running, so the cap check proves nothing',
  );
  expect(maxRunningBeforeFlips, lessThanOrEqualTo(maxConcurrent));
  // each change flips the requirement for every task, so all are re-enqueued
  addTearDown(() => FileDownloader().requireWiFi(RequireWiFi.asSetByTask));
  for (var n = 0; n < 3; n++) {
    await FileDownloader().requireWiFi(
      RequireWiFi.forAllTasks,
      alsoRestartUploads: alsoRestartUploads,
    );
    await Future.delayed(const Duration(seconds: 3));
    await FileDownloader().requireWiFi(
      RequireWiFi.forNoTasks,
      alsoRestartUploads: alsoRestartUploads,
    );
    await Future.delayed(const Duration(seconds: 3));
  }
  flipsDone = true;
  await drained.future.timeout(
    drainTimeout,
    onTimeout: () => fail('queue did not drain: $latestStatus'),
  );
  final (maxRunning, maxRunningAfterFlips) = _maxRunning(statuses);
  // the status updates can't show a canceled upload that keeps transferring,
  // the test server can
  final maxUploadsAtServer = await _maxUploadsAtServer();
  final counts =
      'maxRunning $maxRunning, maxUploadsAtServer $maxUploadsAtServer';
  expect(maxRunning, lessThanOrEqualTo(maxConcurrent), reason: counts);
  expect(maxUploadsAtServer, lessThanOrEqualTo(maxConcurrent), reason: counts);
  expect(
    maxRunningAfterFlips,
    equals(maxConcurrent),
    reason:
        'fewer than maxConcurrent tasks ran after the flips, so a slot was '
        'not released',
  );
  // every slot is free again, so a new batch runs maxConcurrent at once
  final batchStart = statuses.length;
  for (var n = 0; n < maxConcurrent; n++) {
    await FileDownloader().enqueue(createTask());
  }
  await waitForTasksToClear();
  final (maxRunningInNewBatch, _) = _maxRunning(statuses.sublist(batchStart));
  expect(
    maxRunningInNewBatch,
    equals(maxConcurrent),
    reason:
        'fewer than maxConcurrent tasks ran after the drain, so a slot was '
        'not released',
  );
}

/// Returns the most uploads the test server received at once since the last
/// call, and resets that maximum
Future<int> _maxUploadsAtServer() async {
  final response = await FileDownloader().request(
    Request(url: uploadConcurrencyTestUrl),
  );
  return int.parse(response.body);
}

/// Replays [statuses] and returns the most tasks running at once, overall and
/// as counted at runs starting after the flips (below maxConcurrent if a slot
/// is never released)
///
/// A run ends when its task is enqueued again or at the task's last final
/// status. An earlier final status comes from an old run of a restarted
/// upload, which can finish after the task's new run has started
(int, int) _maxRunning(List<(String, TaskStatus, bool)> statuses) {
  final lastFinal = <String, int>{};
  for (var i = 0; i < statuses.length; i++) {
    if (statuses[i].$2.isFinalState) {
      lastFinal[statuses[i].$1] = i;
    }
  }
  final running = <String>{};
  var maxRunning = 0;
  var maxRunningAfterFlips = 0;
  for (var i = 0; i < statuses.length; i++) {
    final (taskId, status, afterFlips) = statuses[i];
    if (status == TaskStatus.running) {
      running.add(taskId);
      if (afterFlips) {
        maxRunningAfterFlips = max(maxRunningAfterFlips, running.length);
      }
    } else if (status == TaskStatus.enqueued || lastFinal[taskId] == i) {
      running.remove(taskId);
    }
    maxRunning = max(maxRunning, running.length);
  }
  return (maxRunning, maxRunningAfterFlips);
}
