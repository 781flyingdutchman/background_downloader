// ignore_for_file: avoid_print

import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/tus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'test_utils.dart';

/// Computes Java/Kotlin 32-bit signed UTF-16 String.hashCode() to match
/// Android notification IDs derived from taskId and groupNotification names.
int javaStringHashCode(String value) {
  var hash = 0;
  for (final codeUnit in value.codeUnits) {
    hash = ((hash * 31) + codeUnit).toSigned(32);
  }
  return hash;
}

Object expectedTaskNotificationId(String taskId) =>
    Platform.isAndroid ? javaStringHashCode(taskId) : taskId;

Object expectedGroupNotificationId(String groupId) => Platform.isAndroid
    ? javaStringHashCode('groupNotification$groupId')
    : 'groupNotification:$groupId';

void main() {
  final createdFiles = <String>[];
  late StreamSubscription<TaskUpdate> updatesSubscription;
  late StreamController<TaskUpdate> broadcastUpdates;
  final statusEvents = <TaskStatusUpdate>[];

  Future<void> trackOutputFile(Task task) async {
    createdFiles.add(await task.filePath());
  }

  Future<String> createUploadFile(String filename, List<int> bytes) async {
    final docsDir = await getApplicationDocumentsDirectory();
    final filePath = p.join(docsDir.path, filename);
    await File(filePath).writeAsBytes(bytes, flush: true);
    createdFiles.add(filePath);
    return filePath;
  }

  Future<List<Map<String, dynamic>>> pollNotifications(
    bool Function(List<Map<String, dynamic>>) predicate, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final deadline = DateTime.now().add(timeout);
    var latest = await FileDownloader().downloaderForTesting
        .testActiveNotifications();
    while (!predicate(latest) && DateTime.now().isBefore(deadline)) {
      await Future.delayed(const Duration(milliseconds: 100));
      latest = await FileDownloader().downloaderForTesting
          .testActiveNotifications();
    }
    return latest;
  }

  Future<TaskStatusUpdate> waitForStatus(
    String taskId,
    TaskStatus target, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final existing = statusEvents
        .where((e) => e.task.taskId == taskId && e.status == target)
        .toList();
    if (existing.isNotEmpty) {
      return existing.first;
    }
    final completer = Completer<TaskStatusUpdate>();
    late StreamSubscription<TaskUpdate> sub;
    sub = broadcastUpdates.stream.listen((update) {
      if (update is TaskStatusUpdate &&
          update.task.taskId == taskId &&
          update.status == target &&
          !completer.isCompleted) {
        completer.complete(update);
      }
    });
    try {
      return await completer.future.timeout(timeout);
    } finally {
      await sub.cancel();
    }
  }

  Future<bool> hasNotificationPermission() async =>
      await FileDownloader().permissions.status(PermissionType.notifications) ==
      PermissionStatus.granted;

  Future<void> requireAndroidNotificationPermission() async {
    if (!Platform.isAndroid) {
      return;
    }
    expect(
      await hasNotificationPermission(),
      isTrue,
      reason:
          'Android POST_NOTIFICATIONS permission must be granted so '
          'NotificationManager.activeNotifications exposes notifications on '
          'Android 13+. Run via ./run_tests.sh -d android notifications_test.dart '
          'or grant via adb shell pm grant '
          'com.bbflight.background_downloader_example '
          'android.permission.POST_NOTIFICATIONS.',
    );
  }

  setUp(() async {
    await defaultSetup();
    statusEvents.clear();
    broadcastUpdates = StreamController<TaskUpdate>.broadcast();
    updatesSubscription = FileDownloader().updates.listen((update) {
      if (update is TaskStatusUpdate) {
        statusEvents.add(update);
      }
      broadcastUpdates.add(update);
    });
    if (Platform.isAndroid || Platform.isIOS) {
      await FileDownloader().downloaderForTesting.testCancelAllNotifications();
    }
    await http.post(Uri.parse('http://$localServerHostPort/tus/reset'));
  });

  tearDown(() async {
    await updatesSubscription.cancel();
    await broadcastUpdates.close();
    await FileDownloader().unregisterLogicalTaskHandler(tusProtocol);
    for (final filePath in createdFiles) {
      final file = File(filePath);
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
    createdFiles.clear();
    await defaultTearDown();
    if (Platform.isAndroid || Platform.isIOS) {
      await FileDownloader().downloaderForTesting.testCancelAllNotifications();
    }
  });

  group('Real OS Notifications', () {
    testWidgets(
      'foreground WorkManager download notification content, actions, and cancel removal',
      timeout: const Timeout(Duration(minutes: 2)),
      (tester) async {
        if (!Platform.isAndroid && !Platform.isIOS) {
          return;
        }
        await requireAndroidNotificationPermission();
        await FileDownloader().configure(
          androidConfig: (Config.runInForeground, Config.always),
        );
        FileDownloader().configureNotification(
          running: const TaskNotification(
            'Downloading {filename}',
            'Progress {progress}',
          ),
          paused: const TaskNotification('Paused {filename}', 'Tap to resume'),
          complete: null,
          progressBar: true,
        );
        final dlTask = DownloadTask(
          url: 'http://$localServerHostPort/files/5MB-test.ZIP?duration=4',
          filename: 'fg_notif.zip',
          priority: 5,
          allowPause: true,
          updates: Updates.statusAndProgress,
        );
        await trackOutputFile(dlTask);

        final iOSGranted = Platform.isIOS && await hasNotificationPermission();
        if (Platform.isIOS && !iOSGranted) {
          print(
            'iOS notification permission not granted on simulator; skipping '
            'delivered notification assertions while verifying lifecycle.',
          );
          expect(
            await FileDownloader().downloaderForTesting
                .testActiveNotifications(),
            isA<List<Map<String, dynamic>>>(),
          );
        }

        expect(await FileDownloader().enqueue(dlTask), isTrue);
        await waitForStatus(dlTask.taskId, TaskStatus.running);

        final expectedId = expectedTaskNotificationId(dlTask.taskId);
        if (Platform.isAndroid || iOSGranted) {
          final active = await pollNotifications(
            (items) => items.any((n) {
              if (n['id'] != expectedId) {
                return false;
              }
              if (Platform.isAndroid) {
                final actions = (n['actions'] as List).cast<String>();
                return actions.contains('Pause');
              }
              return true;
            }),
          );
          final notif = active.firstWhere(
            (n) => n['id'] == expectedId,
            orElse: () => fail(
              'Expected active notification $expectedId not found in $active',
            ),
          );
          expect(notif['title'], equals('Downloading fg_notif.zip'));
          expect(notif['body'] as String, startsWith('Progress '));
          final actions = (notif['actions'] as List).cast<String>();
          expect(actions, containsAll(['Cancel', 'Pause']));
          if (Platform.isAndroid) {
            expect(notif['isForeground'], isTrue);
            expect(notif['progressMax'], equals(100));
          }
        }

        expect(await FileDownloader().cancelTaskWithId(dlTask.taskId), isTrue);
        await waitForStatus(dlTask.taskId, TaskStatus.canceled);

        if (Platform.isAndroid || iOSGranted) {
          final remaining = await pollNotifications(
            (items) => items.every((n) => n['id'] != expectedId),
          );
          expect(remaining.where((n) => n['id'] == expectedId), isEmpty);
        }
      },
    );

    testWidgets(
      'priority-0 UIDT download notification renders displayName and removes on completion',
      timeout: const Timeout(Duration(minutes: 2)),
      (tester) async {
        if (!Platform.isAndroid && !Platform.isIOS) {
          return;
        }
        await requireAndroidNotificationPermission();
        FileDownloader().configureNotification(
          running: const TaskNotification(
            'UIDT {displayName}',
            '{filename} {progress}',
          ),
          complete: null,
          progressBar: true,
        );
        final dlTask = DownloadTask(
          url: 'http://$localServerHostPort/files/5MB-test.ZIP?duration=3',
          filename: 'uidt_notif.zip',
          displayName: 'My Archive',
          priority: 0,
          updates: Updates.statusAndProgress,
        );
        await trackOutputFile(dlTask);

        final iOSGranted = Platform.isIOS && await hasNotificationPermission();
        if (Platform.isIOS && !iOSGranted) {
          print(
            'iOS notification permission not granted on simulator; skipping '
            'delivered notification assertions while verifying lifecycle.',
          );
        }

        expect(await FileDownloader().enqueue(dlTask), isTrue);
        await waitForStatus(dlTask.taskId, TaskStatus.running);

        final expectedId = expectedTaskNotificationId(dlTask.taskId);
        if (Platform.isAndroid || iOSGranted) {
          final active = await pollNotifications(
            (items) => items.any((n) => n['id'] == expectedId),
          );
          final notif = active.firstWhere(
            (n) => n['id'] == expectedId,
            orElse: () => fail(
              'Expected UIDT notification $expectedId not found in $active',
            ),
          );
          expect(notif['title'], equals('UIDT My Archive'));
          expect(notif['body'] as String, startsWith('uidt_notif.zip '));
          final actions = (notif['actions'] as List).cast<String>();
          expect(actions, contains('Cancel'));
        }

        await waitForStatus(dlTask.taskId, TaskStatus.complete);

        if (Platform.isAndroid || iOSGranted) {
          final remaining = await pollNotifications(
            (items) => items.every((n) => n['id'] != expectedId),
          );
          expect(remaining.where((n) => n['id'] == expectedId), isEmpty);
        }
      },
    );

    testWidgets(
      'multi-chunk TusUploadTask shows single parent notification without sub-task spam',
      timeout: const Timeout(Duration(minutes: 2)),
      (tester) async {
        if (!Platform.isAndroid && !Platform.isIOS) {
          return;
        }
        await requireAndroidNotificationPermission();
        await registerTusLogicalTaskHandler();
        await FileDownloader().configure(
          androidConfig: (Config.runInForeground, Config.always),
        );
        FileDownloader().configureNotification(
          running: const TaskNotification(
            'Uploading {displayName}',
            '{filename} {progress}',
          ),
          complete: null,
          progressBar: true,
        );
        final payload = List<int>.generate(32 * 1024, (i) => (i * 13) & 0xff);
        await createUploadFile('tus_notif_upload.bin', payload);

        final tusTask = TusUploadTask.create(
          url: 'http://$localServerHostPort/tus/files?delay=1.5',
          filename: 'tus_notif_upload.bin',
          displayName: 'Big Video',
          chunkSize: 16 * 1024,
          priority: 0,
        );

        final iOSGranted = Platform.isIOS && await hasNotificationPermission();
        if (Platform.isIOS && !iOSGranted) {
          print(
            'iOS notification permission not granted on simulator; skipping '
            'delivered notification assertions while verifying lifecycle.',
          );
        }

        expect(await FileDownloader().enqueue(tusTask), isTrue);
        await waitForStatus(tusTask.taskId, TaskStatus.running);

        final expectedId = expectedTaskNotificationId(tusTask.taskId);
        if (Platform.isAndroid || iOSGranted) {
          final active = await pollNotifications(
            (items) => items.any((n) => n['id'] == expectedId),
          );
          expect(
            active.length,
            equals(1),
            reason:
                'Expected single parent notification (no chunk spam), got $active',
          );
          final notif = active.single;
          expect(notif['id'], equals(expectedId));
          expect(notif['title'], equals('Uploading Big Video'));
          expect(notif['body'] as String, startsWith('tus_notif_upload.bin '));
          final actions = (notif['actions'] as List).cast<String>();
          expect(actions, contains('Cancel'));
        }

        await waitForStatus(tusTask.taskId, TaskStatus.complete);

        if (Platform.isAndroid || iOSGranted) {
          final remaining = await pollNotifications((items) => items.isEmpty);
          expect(remaining, isEmpty);
        }
      },
    );

    testWidgets(
      'group notification aggregates concurrent tasks and removes on completion',
      timeout: const Timeout(Duration(minutes: 2)),
      (tester) async {
        if (!Platform.isAndroid && !Platform.isIOS) {
          return;
        }
        await requireAndroidNotificationPermission();
        const groupId = 'testNotifGroup';
        FileDownloader().configureNotification(
          groupNotificationId: groupId,
          running: const TaskNotification(
            'Group {numFinished}/{numTotal}',
            '{progress}',
          ),
          complete: null,
          progressBar: true,
        );
        final taskA = DownloadTask(
          url: 'http://$localServerHostPort/files/5MB-test.ZIP?duration=3',
          filename: 'grp_a.zip',
          priority: 0,
          updates: Updates.statusAndProgress,
        );
        final taskB = DownloadTask(
          url: 'http://$localServerHostPort/files/5MB-test.ZIP?duration=3',
          filename: 'grp_b.zip',
          priority: 0,
          updates: Updates.statusAndProgress,
        );
        await trackOutputFile(taskA);
        await trackOutputFile(taskB);

        final iOSGranted = Platform.isIOS && await hasNotificationPermission();
        if (Platform.isIOS && !iOSGranted) {
          print(
            'iOS notification permission not granted on simulator; skipping '
            'delivered notification assertions while verifying lifecycle.',
          );
        }

        expect(await FileDownloader().enqueue(taskA), isTrue);
        expect(await FileDownloader().enqueue(taskB), isTrue);

        final expectedGroupId = expectedGroupNotificationId(groupId);
        if (Platform.isAndroid || iOSGranted) {
          final groupTitleRegex = RegExp(r'^Group [01]/2$');
          final active = await pollNotifications(
            (items) => items.any(
              (n) =>
                  n['id'] == expectedGroupId &&
                  groupTitleRegex.hasMatch(n['title'] as String),
            ),
          );
          expect(
            active.length,
            equals(1),
            reason:
                'Expected single aggregated group notification, got $active',
          );
          final notif = active.single;
          expect(notif['id'], equals(expectedGroupId));
          expect(notif['title'] as String, matches(groupTitleRegex));
          final actions = (notif['actions'] as List).cast<String>();
          expect(actions, contains('Cancel'));
        }

        await Future.wait([
          waitForStatus(taskA.taskId, TaskStatus.complete),
          waitForStatus(taskB.taskId, TaskStatus.complete),
        ]);

        if (Platform.isAndroid || iOSGranted) {
          final remaining = await pollNotifications((items) => items.isEmpty);
          expect(remaining, isEmpty);
        }
      },
    );

    testWidgets(
      'completion notification persists when permission is granted',
      timeout: const Timeout(Duration(minutes: 2)),
      (tester) async {
        if (!Platform.isAndroid && !Platform.isIOS) {
          return;
        }
        await requireAndroidNotificationPermission();
        if (Platform.isIOS && !await hasNotificationPermission()) {
          print(
            'Notification permission not granted on iOS simulator; skipping '
            'post-completion notification persistence check.',
          );
          return;
        }
        FileDownloader().configureNotification(
          running: const TaskNotification(
            'Downloading {filename}',
            '{progress}',
          ),
          complete: const TaskNotification('Done {filename}', 'All finished'),
        );
        final dlTask = DownloadTask(
          url: 'http://$localServerHostPort/files/5MB-test.ZIP?duration=0.5',
          filename: 'complete_notif.zip',
          updates: Updates.statusAndProgress,
        );
        await trackOutputFile(dlTask);

        expect(await FileDownloader().enqueue(dlTask), isTrue);
        await waitForStatus(dlTask.taskId, TaskStatus.complete);

        final expectedId = expectedTaskNotificationId(dlTask.taskId);
        final active = await pollNotifications(
          (items) => items.any(
            (n) =>
                n['id'] == expectedId &&
                n['title'] == 'Done complete_notif.zip',
          ),
        );
        final notif = active.firstWhere(
          (n) => n['id'] == expectedId,
          orElse: () => fail(
            'Expected completion notification $expectedId not found in $active',
          ),
        );
        expect(notif['title'], equals('Done complete_notif.zip'));
        expect(notif['body'], equals('All finished'));
      },
    );
  });
}
