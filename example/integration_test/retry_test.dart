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

  group('Native & HoldingQueue retry edge cases', () {
    testWidgets(
      'allTasks includeTasksWaitingToRetry filters waiting retries accurately',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final waitingCompleter = Completer<void>();
        final regularCompleter = Completer<void>();
        final failingTask = DownloadTask(
          url: urlWithFailure,
          filename: defaultFilename,
          retries: 2,
        );
        final regularTask = DownloadTask(
          url: urlWithoutContentLength,
          filename: defaultFilename,
        );
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            statusCallback(update);
            if (update.task.taskId == failingTask.taskId &&
                update.status == TaskStatus.waitingToRetry &&
                !waitingCompleter.isCompleted) {
              waitingCompleter.complete();
            }
            if (update.task.taskId == regularTask.taskId &&
                update.status.isFinalState &&
                !regularCompleter.isCompleted) {
              regularCompleter.complete();
            }
          },
        );
        expect(await FileDownloader().enqueue(failingTask), isTrue);
        expect(await FileDownloader().enqueue(regularTask), isTrue);
        await Future.wait([waitingCompleter.future, regularCompleter.future]);

        final withoutWaiting = await FileDownloader().allTasks(
          includeTasksWaitingToRetry: false,
        );
        expect(withoutWaiting, isEmpty);

        final withWaiting = await FileDownloader().allTasks(
          includeTasksWaitingToRetry: true,
        );
        expect(withWaiting.length, equals(1));
        expect(withWaiting.first.taskId, equals(failingTask.taskId));
        expect(
          withWaiting.first.retriesRemaining,
          lessThan(failingTask.retries),
        );

        await FileDownloader().cancelTasksWithIds([failingTask.taskId]);
      },
    );

    testWidgets(
      'retries respect HoldingQueue maxConcurrent limit',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        expect(
          (await FileDownloader().configure(
            globalConfig: (Config.holdingQueue, (1, null, null)),
          )).toString(),
          equals('[(holdingQueue, )]'),
        );
        final docsDir = await getApplicationDocumentsDirectory();
        final slowFilename = 'slow_retry_blocker.zip';
        addTearDown(() {
          try {
            File(join(docsDir.path, slowFilename)).deleteSync();
          } on FileSystemException {}
        });

        final waitingCompleter = Completer<void>();
        final slowRunningCompleter = Completer<void>();
        final slowDoneCompleter = Completer<void>();
        final retryDoneCompleter = Completer<void>();

        final failingTask = DownloadTask(
          url: urlWithFailure,
          filename: defaultFilename,
          retries: 1,
        );
        final slowTask = DownloadTask(
          url: urlWithLongContentLength,
          filename: slowFilename,
        );

        var runningCount = 0;
        var maxRunningCount = 0;
        DateTime? slowCompletedAt;
        DateTime? retryFinalAt;

        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.status == TaskStatus.running) {
              runningCount++;
              maxRunningCount = max(maxRunningCount, runningCount);
            } else if (update.status == TaskStatus.waitingToRetry ||
                update.status.isFinalState) {
              if (runningCount > 0) {
                runningCount--;
              }
            }

            if (update.task.taskId == failingTask.taskId) {
              if (update.status == TaskStatus.waitingToRetry &&
                  !waitingCompleter.isCompleted) {
                waitingCompleter.complete();
              } else if (update.status.isFinalState &&
                  !retryDoneCompleter.isCompleted) {
                retryFinalAt = DateTime.now();
                retryDoneCompleter.complete();
              }
            } else if (update.task.taskId == slowTask.taskId) {
              if (update.status == TaskStatus.running &&
                  !slowRunningCompleter.isCompleted) {
                slowRunningCompleter.complete();
              } else if (update.status.isFinalState &&
                  !slowDoneCompleter.isCompleted) {
                slowCompletedAt = DateTime.now();
                slowDoneCompleter.complete();
              }
            }
          },
        );

        expect(await FileDownloader().enqueue(failingTask), isTrue);
        await waitingCompleter.future;
        // Slot was released while failingTask sleeps; slowTask starts and holds the single slot
        expect(await FileDownloader().enqueue(slowTask), isTrue);
        await slowRunningCompleter.future;

        await Future.wait([
          slowDoneCompleter.future,
          retryDoneCompleter.future,
        ]);
        expect(maxRunningCount, equals(1));
        expect(slowCompletedAt, isNotNull);
        expect(retryFinalAt, isNotNull);
        expect(retryFinalAt!.isBefore(slowCompletedAt!), isFalse);
      },
    );

    testWidgets(
      'rescheduleKilledTasks does not double-enqueue live waitingToRetry task',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        await FileDownloader().database.deleteAllRecords();
        addTearDown(() async => FileDownloader().database.deleteAllRecords());
        await FileDownloader().trackTasks();

        final waitingCompleter = Completer<void>();
        final doneCompleter = Completer<void>();
        final events = <TaskStatus>[];
        final failingTask = DownloadTask(
          url: urlWithFailure,
          filename: defaultFilename,
          retries: 1,
        );
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.task.taskId != failingTask.taskId) return;
            events.add(update.status);
            if (update.status == TaskStatus.waitingToRetry &&
                !waitingCompleter.isCompleted) {
              waitingCompleter.complete();
            } else if (update.status.isFinalState &&
                !doneCompleter.isCompleted) {
              doneCompleter.complete();
            }
          },
        );

        expect(await FileDownloader().enqueue(failingTask), isTrue);
        await waitingCompleter.future;
        await Future.delayed(const Duration(milliseconds: 250));

        final (succeeded, failed) = await FileDownloader()
            .rescheduleKilledTasks();
        expect(succeeded, isEmpty);
        expect(failed, isEmpty);

        await doneCompleter.future;
        expect(
          events,
          equals([
            TaskStatus.enqueued,
            TaskStatus.running,
            TaskStatus.waitingToRetry,
            TaskStatus.enqueued,
            TaskStatus.running,
            TaskStatus.failed,
          ]),
        );
      },
    );

    testWidgets(
      'reset cancels waitingToRetry tasks and returns accurate count',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        var waitingCount = 0;
        final bothWaiting = Completer<void>();
        final task1 = DownloadTask(
          url: urlWithFailure,
          filename: 'reset_retry_1.bin',
          group: 'someGroup',
          retries: 2,
        );
        final task2 = DownloadTask(
          url: urlWithFailure,
          filename: 'reset_retry_2.bin',
          group: 'someGroup',
          retries: 2,
        );
        FileDownloader().registerCallbacks(
          group: 'someGroup',
          taskStatusCallback: (update) {
            if (update.status == TaskStatus.waitingToRetry) {
              waitingCount++;
              if (waitingCount == 2 && !bothWaiting.isCompleted) {
                bothWaiting.complete();
              }
            }
          },
        );

        expect(await FileDownloader().enqueue(task1), isTrue);
        expect(await FileDownloader().enqueue(task2), isTrue);
        await bothWaiting.future;

        final resetCount = await FileDownloader().reset(group: 'someGroup');
        expect(resetCount, equals(2));
        expect(await FileDownloader().allTasks(group: 'someGroup'), isEmpty);
      },
    );

    testWidgets(
      'pause returns false while waitingToRetry without disrupting retry',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final waitingCompleter = Completer<void>();
        final failingTask = DownloadTask(
          url: urlWithFailure,
          filename: defaultFilename,
          allowPause: true,
          retries: 1,
        );
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            statusCallback(update);
            if (update.task.taskId == failingTask.taskId &&
                update.status == TaskStatus.waitingToRetry &&
                !waitingCompleter.isCompleted) {
              waitingCompleter.complete();
            }
          },
        );

        expect(await FileDownloader().enqueue(failingTask), isTrue);
        await waitingCompleter.future;

        expect(await FileDownloader().pause(failingTask), isFalse);
        await statusCallbackCompleter.future;
        expect(lastStatus, equals(TaskStatus.failed));
        expect(statusCallbackCounter, equals(6));
      },
    );

    testWidgets(
      're-enqueuing same taskId while waitingToRetry supersedes pending retry',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final waitingCompleter = Completer<void>();
        final completedCompleter = Completer<void>();
        final docsDir = await getApplicationDocumentsDirectory();
        final supersededFilename = 'superseded_retry.bin';
        addTearDown(() {
          try {
            File(join(docsDir.path, supersededFilename)).deleteSync();
          } on FileSystemException {}
        });

        const sharedTaskId = 'retry_supersede_test_id';
        final events = <TaskStatus>[];
        FileDownloader().registerCallbacks(
          taskStatusCallback: (update) {
            if (update.task.taskId != sharedTaskId) return;
            events.add(update.status);
            if (update.status == TaskStatus.waitingToRetry &&
                !waitingCompleter.isCompleted) {
              waitingCompleter.complete();
            } else if (update.status == TaskStatus.complete &&
                !completedCompleter.isCompleted) {
              completedCompleter.complete();
            }
          },
        );

        final firstTask = DownloadTask(
          taskId: sharedTaskId,
          url: urlWithFailure,
          filename: supersededFilename,
          retries: 2,
        );
        expect(await FileDownloader().enqueue(firstTask), isTrue);
        await waitingCompleter.future;

        final replacementTask = DownloadTask(
          taskId: sharedTaskId,
          url: urlWithoutContentLength,
          filename: supersededFilename,
          retries: 0,
        );
        expect(await FileDownloader().enqueue(replacementTask), isTrue);
        await completedCompleter.future;

        // Wait past initial 2s retry window to ensure old scheduled retry never fires
        await Future.delayed(const Duration(seconds: 3));
        expect(
          events,
          equals([
            TaskStatus.enqueued,
            TaskStatus.running,
            TaskStatus.waitingToRetry,
            TaskStatus.enqueued,
            TaskStatus.running,
            TaskStatus.complete,
          ]),
        );
      },
    );
  });

  group('Retries', () {
    testWidgets(
      'basic retry logic',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        FileDownloader().registerCallbacks(taskStatusCallback: statusCallback);
        expect(retryTask.retriesRemaining, equals(retryTask.retries));
        expect(await FileDownloader().enqueue(retryTask), isTrue);
        Task? retriedTask;
        var attempts = 0;
        while (attempts < 40) {
          await Future.delayed(const Duration(milliseconds: 200));
          retriedTask = await FileDownloader().taskForId(retryTask.taskId);
          if (retriedTask != null &&
              retriedTask.retriesRemaining < retryTask.retries) {
            break;
          }
          attempts++;
        }
        expect(retriedTask, equals(retryTask));
        if (retriedTask != null) {
          expect(retriedTask.retriesRemaining, lessThan(retryTask.retries));
        }
        await statusCallbackCompleter.future;
        expect(lastStatus, equals(TaskStatus.failed));
        // enqueued, running, waitingToRetry/failed for each try
        expect(statusCallbackCounter, equals((retryTask.retries + 1) * 3));
      },
    );

    testWidgets(
      'basic with progress updates',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );
        final retryTaskWithProgress = retryTask.copyWith(
          updates: Updates.statusAndProgress,
        );
        expect(await FileDownloader().enqueue(retryTaskWithProgress), isTrue);
        await Future.delayed(const Duration(seconds: 6));
        expect(lastProgress, equals(progressWaitingToRetry));
        // iOS emits 0.0 & 0.999 progress updates for a 403 response with the
        // text of the response, before sharing the response code, triggering
        // the -4.0 progress response.
        // On other platforms, only 0.0 & -4.0 is emitted
        expect(progressCallbackCounter, equals(Platform.isIOS ? 6 : 4));
        await statusCallbackCompleter.future;
        expect(lastStatus, equals(TaskStatus.failed));
        // wait a sec for the last progress update
        await Future.delayed(const Duration(seconds: 1));
        expect(lastProgress, equals(progressFailed));
      },
    );

    testWidgets(
      'retry with cancellation',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        FileDownloader().registerCallbacks(taskStatusCallback: statusCallback);
        expect(await FileDownloader().enqueue(retryTask), isTrue);
        await Future.delayed(const Duration(seconds: 6));
        final retriedTask = await FileDownloader().taskForId(retryTask.taskId);
        expect(retriedTask, equals(retryTask));
        if (retriedTask != null) {
          expect(retriedTask.retriesRemaining, lessThan(retriedTask.retries));
          expect(
            await FileDownloader().cancelTasksWithIds([retriedTask.taskId]),
            isTrue,
          );
          await statusCallbackCompleter.future;
          expect(lastStatus, equals(TaskStatus.canceled));
          // 3 callbacks for each try, plus one for cancel
          expect(
            statusCallbackCounter,
            equals(
              (retriedTask.retries - retriedTask.retriesRemaining) * 3 + 1,
            ),
          );
        }
        expect(await FileDownloader().taskForId(retryTask.taskId), isNull);
      },
    );

    testWidgets(
      'retry progress updates with cancellation',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );
        final retryTaskWithProgress = retryTask.copyWith(
          updates: Updates.statusAndProgress,
        );
        expect(await FileDownloader().enqueue(retryTaskWithProgress), isTrue);
        expect(progressCallbackCounter, equals(0));
        await Future.delayed(const Duration(seconds: 6));
        expect(lastProgress, equals(progressWaitingToRetry));
        // iOS emits 0.0 & 0.999 progress updates for a 403 response with the
        // text of the response, before sharing the response code, triggering
        // the -4.0 progress response.
        // On other platforms, only 0.0 & -4.0 is emitted
        expect(progressCallbackCounter, equals(Platform.isIOS ? 6 : 4));
        final retriedTask = await FileDownloader().taskForId(retryTask.taskId);
        expect(retriedTask, equals(retryTask));
        if (retriedTask != null) {
          expect(retriedTask.retriesRemaining, lessThan(retriedTask.retries));
          expect(
            await FileDownloader().cancelTasksWithIds([retriedTask.taskId]),
            isTrue,
          );
          await statusCallbackCompleter.future;
          expect(lastStatus, equals(TaskStatus.canceled));
          await Future.delayed(const Duration(milliseconds: 500));
          expect(lastProgress, equals(progressCanceled));
          expect(await FileDownloader().taskForId(retryTask.taskId), isNull);
        }
      },
    );

    testWidgets(
      'queue management: taskForId with retries',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        FileDownloader().registerCallbacks(taskStatusCallback: statusCallback);
        expect(await FileDownloader().enqueue(retryTask), isTrue);
        expect(await FileDownloader().enqueue(task), isTrue); // regular task
        expect(
          await FileDownloader().taskForId(retryTask.taskId),
          equals(retryTask),
        );
        expect(await FileDownloader().taskForId(task.taskId), equals(task));
        await Future.delayed(const Duration(seconds: 4));
        // after wait the regular task has disappeared
        expect(
          await FileDownloader().taskForId(retryTask.taskId),
          equals(retryTask),
        );
        expect(await FileDownloader().taskForId(task.taskId), isNull);
        await FileDownloader().cancelTasksWithIds([retryTask.taskId]);
      },
    );

    testWidgets(
      '[*] resume on failure',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        // this test requires manual failure while the task is downloading
        // and therefore does NOT fail if the task completes normally
        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );
        task = DownloadTask(
          url: urlWithLongContentLength,
          updates: Updates.statusAndProgress,
        );
        expect(await FileDownloader().enqueue(task), isTrue);
        await someProgressCompleter.future;
        expect(
          await FileDownloader().taskCanResume(task),
          isFalse,
        ); // allowPause not set
        print('FAIL TASK NOW!');
        await statusCallbackCompleter.future;
        if (lastStatus == TaskStatus.failed) {
          // manual fail succeeded, we should have resume data
          expect(
            await FileDownloader().downloaderForTesting.getResumeData(
              task.taskId,
            ),
            isNotNull,
          );
          expect(await FileDownloader().taskCanResume(task), isTrue);
          // reset and resume the task
          statusCallbackCompleter = Completer();
          someProgressCompleter = Completer();
          expect(await FileDownloader().resume(task), isTrue);
          await statusCallbackCompleter.future;
          expect(lastStatus, equals(TaskStatus.complete));
        } else {
          print(
            'Test skipped because task was not failed manually. Task status = $lastStatus',
          );
        }
      },
    );

    testWidgets(
      '[*] resume on retry',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        // this test requires manual failure while the task is downloading
        // and therefore does NOT fail if the task completes normally
        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );
        task = DownloadTask(
          url: urlWithLongContentLength,
          updates: Updates.statusAndProgress,
          retries: 2,
        );
        expect(await FileDownloader().enqueue(task), isTrue);
        await someProgressCompleter.future;
        expect(
          await FileDownloader().taskCanResume(task),
          isFalse,
        ); // allowPause not set
        print('FAIL TASK NOW!');
        await statusCallbackCompleter.future;
        expect(lastStatus, equals(TaskStatus.complete));
      },
    );
  });
}
