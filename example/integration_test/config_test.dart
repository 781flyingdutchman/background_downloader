// ignore_for_file: avoid_print, empty_catches

import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/desktop/desktop_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' hide equals;
import 'package:path_provider/path_provider.dart';

import 'test_utils.dart';

/// Helper to get a unique custom temporary directory
Future<Directory> getCustomTempDir({String suffix = ''}) async {
  final base = await getTemporaryDirectory();
  final name = 'custom_temp_${DateTime.now().millisecondsSinceEpoch}$suffix';
  return Directory(join(base.path, name));
}

void main() {
  setUp(defaultSetup);

  tearDown(() async {
    // Reset tempFilePath config to default after each test
    await FileDownloader().configure(
      globalConfig: (Config.tempFilePath, Config.never),
    );
    await FileDownloader().configure(globalConfig: (Config.mTLS, false));
    await FileDownloader().configure(
      globalConfig: (Config.requestTimeout, null),
    );
    await FileDownloader().configure(
      globalConfig: (Config.allowResumeOnWeakEtag, false),
    );
    await defaultTearDown();
  });

  group('Config.tempFilePath', () {
    test(
      'configure tempFilePath returns expected status per platform',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final customDir = await getCustomTempDir();
        final customPath = customDir.path;

        // Test globalConfig
        final result = await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, customPath),
        );
        expect(result.length, equals(1));
        expect(result.first.$1, equals(Config.tempFilePath));
        if (Platform.isIOS) {
          expect(result.first.$2, equals('not implemented'));
        } else {
          expect(result.first.$2, equals(''));
        }

        // Test reset with Config.never
        final resetResultNever = await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, Config.never),
        );
        expect(resetResultNever.first.$1, equals(Config.tempFilePath));
        if (Platform.isIOS) {
          expect(resetResultNever.first.$2, equals('not implemented'));
        } else {
          expect(resetResultNever.first.$2, equals(''));
        }

        // Test reset with false
        final resetResultFalse = await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, false),
        );
        expect(resetResultFalse.first.$1, equals(Config.tempFilePath));
        if (Platform.isIOS) {
          expect(resetResultFalse.first.$2, equals('not implemented'));
        } else {
          expect(resetResultFalse.first.$2, equals(''));
        }

        // Test reset with empty string
        final resetResultEmpty = await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, ''),
        );
        expect(resetResultEmpty.first.$1, equals(Config.tempFilePath));
        if (Platform.isIOS) {
          expect(resetResultEmpty.first.$2, equals('not implemented'));
        } else {
          expect(resetResultEmpty.first.$2, equals(''));
        }

        // Test platform-specific configurations
        if (Platform.isAndroid) {
          final androidResult = await FileDownloader().configure(
            androidConfig: (Config.tempFilePath, customPath),
          );
          expect(androidResult.first.$1, equals(Config.tempFilePath));
          expect(androidResult.first.$2, equals(''));
        } else if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
          final desktopResult = await FileDownloader().configure(
            desktopConfig: (Config.tempFilePath, customPath),
          );
          expect(desktopResult.first.$1, equals(Config.tempFilePath));
          expect(desktopResult.first.$2, equals(''));
        } else if (Platform.isIOS) {
          final iOSResult = await FileDownloader().configure(
            iOSConfig: (Config.tempFilePath, customPath),
          );
          expect(iOSResult.first.$1, equals(Config.tempFilePath));
          expect(iOSResult.first.$2, equals('not implemented'));
        }
      },
    );

    testWidgets(
      'download completes successfully with tempFilePath configured',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final customDir = await getCustomTempDir();
        if (!customDir.existsSync()) {
          customDir.createSync(recursive: true);
        }

        await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, customDir.path),
        );

        FileDownloader().registerCallbacks(taskStatusCallback: statusCallback);
        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.status,
        );

        final docDir = await getApplicationDocumentsDirectory();
        final destinationFile = File(join(docDir.path, largeFilename));
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }

        final result = await FileDownloader().download(task);
        expect(result.status, equals(TaskStatus.complete));
        expect(destinationFile.existsSync(), isTrue);
        expect(
          destinationFile.lengthSync(),
          equals(urlWithContentLengthFileSize),
        );

        // Clean up
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }
        if (customDir.existsSync()) {
          customDir.deleteSync(recursive: true);
        }
      },
    );

    testWidgets(
      'temp file is placed in custom directory during pause and cleaned up on completion',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final customDir = await getCustomTempDir();
        if (!customDir.existsSync()) {
          customDir.createSync(recursive: true);
        }

        await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, customDir.path),
        );

        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );

        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.statusAndProgress,
          allowPause: true,
        );

        final docDir = await getApplicationDocumentsDirectory();
        final destinationFile = File(join(docDir.path, largeFilename));
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }

        expect(await FileDownloader().enqueue(task), isTrue);
        await someProgressCompleter.future;

        expect(await FileDownloader().pause(task), isTrue);
        await Future.delayed(const Duration(milliseconds: 500));
        expect(lastStatus, equals(TaskStatus.paused));

        final downloader = FileDownloader().downloaderForTesting;
        final resumeData = await downloader.getResumeData(task.taskId);
        expect(resumeData, isNotNull);

        final tempFilePath = resumeData!.tempFilepath;
        expect(tempFilePath.startsWith(customDir.path), isTrue);
        expect(File(tempFilePath).existsSync(), isTrue);
        expect(
          File(tempFilePath).lengthSync(),
          equals(resumeData.requiredStartByte),
        );

        // Resume and verify completion cleans up temp file
        statusCallbackCompleter = Completer<void>();
        expect(await FileDownloader().resume(task), isTrue);
        await statusCallbackCompleter.future;
        expect(lastStatus, equals(TaskStatus.complete));

        expect(destinationFile.existsSync(), isTrue);
        expect(
          destinationFile.lengthSync(),
          equals(urlWithContentLengthFileSize),
        );
        expect(File(tempFilePath).existsSync(), isFalse);

        // Clean up
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }
        if (customDir.existsSync()) {
          customDir.deleteSync(recursive: true);
        }
      },
      skip: Platform.isIOS,
    );

    testWidgets(
      'custom temp directory is created automatically if it does not exist',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final customDir = await getCustomTempDir(suffix: '_nonexistent/nested');
        if (customDir.existsSync()) {
          customDir.deleteSync(recursive: true);
        }
        expect(customDir.existsSync(), isFalse);

        await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, customDir.path),
        );

        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );

        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.statusAndProgress,
          allowPause: true,
        );

        expect(await FileDownloader().enqueue(task), isTrue);
        await someProgressCompleter.future;

        expect(await FileDownloader().pause(task), isTrue);
        await Future.delayed(const Duration(milliseconds: 500));
        expect(lastStatus, equals(TaskStatus.paused));

        // Verify directory was created
        expect(customDir.existsSync(), isTrue);

        final downloader = FileDownloader().downloaderForTesting;
        final resumeData = await downloader.getResumeData(task.taskId);
        expect(resumeData, isNotNull);

        final tempFilePath = resumeData!.tempFilepath;
        expect(tempFilePath.startsWith(customDir.path), isTrue);
        expect(File(tempFilePath).existsSync(), isTrue);

        // Cancel and verify cleanup
        expect(
          await FileDownloader().cancelTasksWithIds([task.taskId]),
          isTrue,
        );
        await Future.delayed(const Duration(milliseconds: 300));
        expect(lastStatus, equals(TaskStatus.canceled));
        expect(File(tempFilePath).existsSync(), isFalse);

        if (customDir.existsSync()) {
          customDir.deleteSync(recursive: true);
        }
      },
      skip: Platform.isIOS,
    );

    testWidgets(
      'task cancellation deletes temp file in custom directory',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final customDir = await getCustomTempDir();
        if (!customDir.existsSync()) {
          customDir.createSync(recursive: true);
        }

        await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, customDir.path),
        );

        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );

        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.statusAndProgress,
          allowPause: true,
        );

        expect(await FileDownloader().enqueue(task), isTrue);
        await someProgressCompleter.future;

        expect(await FileDownloader().pause(task), isTrue);
        await Future.delayed(const Duration(milliseconds: 500));
        expect(lastStatus, equals(TaskStatus.paused));

        final downloader = FileDownloader().downloaderForTesting;
        final resumeData = await downloader.getResumeData(task.taskId);
        expect(resumeData, isNotNull);

        final tempFilePath = resumeData!.tempFilepath;
        expect(File(tempFilePath).existsSync(), isTrue);
        expect(tempFilePath.startsWith(customDir.path), isTrue);

        // Cancel task and verify temp file is deleted
        expect(
          await FileDownloader().cancelTasksWithIds([task.taskId]),
          isTrue,
        );
        await Future.delayed(const Duration(milliseconds: 300));
        expect(lastStatus, equals(TaskStatus.canceled));
        expect(File(tempFilePath).existsSync(), isFalse);

        if (customDir.existsSync()) {
          customDir.deleteSync(recursive: true);
        }
      },
      skip: Platform.isIOS,
    );

    testWidgets(
      'resetting tempFilePath reverts to default temp directory',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        final customDir = await getCustomTempDir();
        if (!customDir.existsSync()) {
          customDir.createSync(recursive: true);
        }

        // Configure custom path first
        await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, customDir.path),
        );

        // Then reset to default
        await FileDownloader().configure(
          globalConfig: (Config.tempFilePath, Config.never),
        );

        FileDownloader().registerCallbacks(
          taskStatusCallback: statusCallback,
          taskProgressCallback: progressCallback,
        );

        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.statusAndProgress,
          allowPause: true,
        );

        expect(await FileDownloader().enqueue(task), isTrue);
        await someProgressCompleter.future;

        expect(await FileDownloader().pause(task), isTrue);
        await Future.delayed(const Duration(milliseconds: 500));
        expect(lastStatus, equals(TaskStatus.paused));

        final downloader = FileDownloader().downloaderForTesting;
        final resumeData = await downloader.getResumeData(task.taskId);
        expect(resumeData, isNotNull);

        final tempFilePath = resumeData!.tempFilepath;
        expect(File(tempFilePath).existsSync(), isTrue);
        // Verify it is NOT using the custom directory
        expect(tempFilePath.startsWith(customDir.path), isFalse);

        // Clean up task
        await FileDownloader().cancelTasksWithIds([task.taskId]);

        if (customDir.existsSync()) {
          customDir.deleteSync(recursive: true);
        }
      },
      skip: Platform.isIOS,
    );
  });

  group('Config.mTLS', () {
    test(
      'configure mTLS returns expected status per platform',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        const config = MTLSConfig(
          host: 'api.example.com',
          certificateBytes: [1, 2, 3, 4],
          privateKeyBytes: [5, 6, 7, 8],
        );

        // Test globalConfig
        final result = await FileDownloader().configure(
          globalConfig: (Config.mTLS, config),
        );
        expect(result.length, equals(1));
        expect(result.first.$1, equals(Config.mTLS));
        if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
          expect(result.first.$2, equals(''));
        } else {
          expect(result.first.$2, equals('not implemented'));
        }

        // Test reset with false
        final resetResultFalse = await FileDownloader().configure(
          globalConfig: (Config.mTLS, false),
        );
        expect(resetResultFalse.first.$1, equals(Config.mTLS));
        if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
          expect(resetResultFalse.first.$2, equals(''));
        } else {
          expect(resetResultFalse.first.$2, equals('not implemented'));
        }

        // Test reset with null
        final resetResultNull = await FileDownloader().configure(
          globalConfig: (Config.mTLS, null),
        );
        expect(resetResultNull.first.$1, equals(Config.mTLS));
        if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
          expect(resetResultNull.first.$2, equals(''));
        } else {
          expect(resetResultNull.first.$2, equals('not implemented'));
        }

        // Test platform-specific configurations
        if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
          final desktopResult = await FileDownloader().configure(
            desktopConfig: (Config.mTLS, config),
          );
          expect(desktopResult.first.$1, equals(Config.mTLS));
          expect(desktopResult.first.$2, equals(''));
        } else if (Platform.isAndroid) {
          final androidResult = await FileDownloader().configure(
            androidConfig: (Config.mTLS, config),
          );
          expect(androidResult.first.$1, equals(Config.mTLS));
          expect(androidResult.first.$2, equals('not implemented'));
        } else if (Platform.isIOS) {
          final iOSResult = await FileDownloader().configure(
            iOSConfig: (Config.mTLS, config),
          );
          expect(iOSResult.first.$1, equals(Config.mTLS));
          expect(iOSResult.first.$2, equals('not implemented'));
        }
      },
    );

    test(
      'configure multiple host-specific mTLS entries and reset per host',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        const configA = MTLSConfig(
          host: 'server-a.example.com',
          certificateBytes: [1, 2, 3],
          privateKeyBytes: [4, 5, 6],
        );
        const configB = MTLSConfig(
          host: 'server-b.example.com',
          certificateBytes: [7, 8, 9],
          privateKeyBytes: [10, 11, 12],
        );

        final result = await FileDownloader().configure(
          desktopConfig: [(Config.mTLS, configA), (Config.mTLS, configB)],
        );

        expect(result.length, equals(2));
        expect(result.every((r) => r.$1 == Config.mTLS && r.$2 == ''), isTrue);
        expect(DesktopDownloader.mtlsConfigs.length, equals(2));
        expect(
          DesktopDownloader.mtlsConfigs.map((c) => c.host),
          containsAll(['server-a.example.com', 'server-b.example.com']),
        );

        // Reset server-a only
        await FileDownloader().configure(
          desktopConfig: (
            Config.mTLS,
            const MTLSConfig(host: 'server-a.example.com'),
          ),
        );
        expect(DesktopDownloader.mtlsConfigs.length, equals(1));
        expect(
          DesktopDownloader.mtlsConfigs.first.host,
          equals('server-b.example.com'),
        );

        // Reset all with false
        await FileDownloader().configure(desktopConfig: (Config.mTLS, false));
        expect(DesktopDownloader.mtlsConfigs, isEmpty);
      },
      skip: !(Platform.isMacOS || Platform.isLinux || Platform.isWindows),
    );

    testWidgets(
      'download completes successfully when mTLS is configured for an unrelated host',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        const unrelatedConfig = MTLSConfig(
          host: 'unrelated.secure.example.com',
          certificateBytes: [1, 2, 3],
          privateKeyBytes: [4, 5, 6],
        );

        await FileDownloader().configure(
          desktopConfig: (Config.mTLS, unrelatedConfig),
        );

        FileDownloader().registerCallbacks(taskStatusCallback: statusCallback);
        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.status,
        );

        final docDir = await getApplicationDocumentsDirectory();
        final destinationFile = File(join(docDir.path, largeFilename));
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }

        final result = await FileDownloader().download(task);
        expect(result.status, equals(TaskStatus.complete));
        expect(destinationFile.existsSync(), isTrue);
        expect(
          destinationFile.lengthSync(),
          equals(urlWithContentLengthFileSize),
        );

        // Clean up
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }
      },
      skip: !(Platform.isMacOS || Platform.isLinux || Platform.isWindows),
    );

    testWidgets(
      'download to host matching mTLS configuration uses dedicated mTLS HTTP client and applies SecurityContext',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        const localConfig = MTLSConfig(
          host: '127.0.0.1',
          certificateBytes: [1, 2, 3],
          privateKeyBytes: [4, 5, 6],
        );

        await FileDownloader().configure(
          desktopConfig: (Config.mTLS, localConfig),
        );

        FileDownloader().registerCallbacks(taskStatusCallback: statusCallback);
        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.status,
        );

        final result = await FileDownloader().download(task);
        // Fails because [1, 2, 3] is invalid PKCS/X509 data, proving the mTLS client is used and SecurityContext is applied
        expect(result.status, equals(TaskStatus.failed));
        expect(result.exception?.description, contains('Certificate'));
      },
      skip: !(Platform.isMacOS || Platform.isLinux || Platform.isWindows),
    );

    testWidgets(
      'download completes successfully after mTLS is configured and reset',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        const config = MTLSConfig(
          certificateBytes: [1, 2, 3],
          privateKeyBytes: [4, 5, 6],
        );

        await FileDownloader().configure(desktopConfig: (Config.mTLS, config));
        await FileDownloader().configure(desktopConfig: (Config.mTLS, false));

        FileDownloader().registerCallbacks(taskStatusCallback: statusCallback);
        task = DownloadTask(
          url: urlWithContentLength,
          filename: largeFilename,
          updates: Updates.status,
        );

        final docDir = await getApplicationDocumentsDirectory();
        final destinationFile = File(join(docDir.path, largeFilename));
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }

        final result = await FileDownloader().download(task);
        expect(result.status, equals(TaskStatus.complete));
        expect(destinationFile.existsSync(), isTrue);
        expect(
          destinationFile.lengthSync(),
          equals(urlWithContentLengthFileSize),
        );

        // Clean up
        if (destinationFile.existsSync()) {
          destinationFile.deleteSync();
        }
      },
      skip: !(Platform.isMacOS || Platform.isLinux || Platform.isWindows),
    );
  });

  group('Config.requestTimeout', () {
    testWidgets(
      'task fails with connection timeout when server delays response beyond requestTimeout',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        try {
          // Configure requestTimeout to 2 seconds
          await FileDownloader().configure(
            globalConfig: (Config.requestTimeout, const Duration(seconds: 2)),
          );

          FileDownloader().registerCallbacks(
            taskStatusCallback: statusCallback,
          );
          // Test endpoint /delay/10 delays for 10 seconds before sending headers
          final delayUrl = 'http://$localServerHostPort/delay/10';
          final delayTask = DownloadTask(
            url: delayUrl,
            filename: 'delay_test.txt',
            updates: Updates.status,
            retries: 0,
          );

          statusCallbackCompleter = Completer<void>();
          final stopwatch = Stopwatch()..start();
          expect(await FileDownloader().enqueue(delayTask), isTrue);
          await statusCallbackCompleter.future;
          stopwatch.stop();

          expect(lastStatus, equals(TaskStatus.failed));
          expect(lastException, isA<TaskConnectionException>());
          // Ensure it timed out around requestTimeout (~2-5 seconds), well before 10 seconds
          expect(stopwatch.elapsed.inSeconds, lessThan(8));
          expect(
            (await FileDownloader().allTasks()).where(
              (t) => t.taskId == delayTask.taskId,
            ),
            isEmpty,
          );
        } finally {
          // Always reset requestTimeout to default
          await FileDownloader().configure(
            globalConfig: (Config.requestTimeout, null),
          );
        }
      },
      skip: Platform.isIOS, // iOS background URLSession ignores timeoutIntervalForRequest by Apple design
    );

    testWidgets(
      'pause while waiting for response, then timeout, does not leave task paused without resume data',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        try {
          await FileDownloader().configure(
            globalConfig: (Config.requestTimeout, const Duration(seconds: 3)),
          );
          final statuses = <TaskStatus>[];
          final runningCompleter = Completer<void>();
          final endCompleter = Completer<void>();
          FileDownloader().registerCallbacks(
            taskStatusCallback: (update) {
              statuses.add(update.status);
              lastException = update.exception;
              if (update.status == TaskStatus.running &&
                  !runningCompleter.isCompleted) {
                runningCompleter.complete();
              }
              if ((update.status.isFinalState ||
                      update.status == TaskStatus.paused) &&
                  !endCompleter.isCompleted) {
                endCompleter.complete();
              }
            },
          );
          // Test endpoint /delay/10 delays for 10 seconds before sending headers
          final delayTask = DownloadTask(
            url: 'http://$localServerHostPort/delay/10',
            filename: 'delay_pause_test.txt',
            updates: Updates.status,
            allowPause: true,
          );
          expect(await FileDownloader().enqueue(delayTask), isTrue);
          await runningCompleter.future;
          await Future.delayed(const Duration(milliseconds: 500));
          await FileDownloader().pause(delayTask);
          await endCompleter.future.timeout(const Duration(seconds: 30));
          print('Statuses: $statuses');
          // a paused task must be resumable, otherwise the task must fail
          if (statuses.last == TaskStatus.paused) {
            expect(await FileDownloader().resume(delayTask), isTrue);
            await FileDownloader().cancel(delayTask);
          } else {
            expect(statuses.last, equals(TaskStatus.failed));
          }
          await Future.delayed(const Duration(seconds: 1));
          // after running, internal 'enqueued' timeout signal must not leak
          expect(
            statuses.skipWhile((s) => s != TaskStatus.running),
            isNot(contains(TaskStatus.enqueued)),
          );
        } finally {
          await FileDownloader().configure(
            globalConfig: (Config.requestTimeout, null),
          );
        }
      },
      skip: Platform.isIOS, // iOS background URLSession ignores timeoutIntervalForRequest by Apple design
    );
  });

  group('Config.allowResumeOnWeakEtag', () {
    Future<void> configureAllowResumeOnWeakEtag(bool allow) async {
      final result = await FileDownloader().configure(
        globalConfig: (Config.allowResumeOnWeakEtag, allow),
      );
      expect(result, equals([(Config.allowResumeOnWeakEtag, '')]));
    }

    Future<(DownloadTask, File, ResumeData?)> pauseAndResume({
      required String url,
      String? overrideETag,
    }) async {
      final pausedCompleter = Completer<void>();
      FileDownloader().registerCallbacks(
        taskStatusCallback: (update) {
          statusCallback(update);
          if (update.status == TaskStatus.paused &&
              !pausedCompleter.isCompleted) {
            pausedCompleter.complete();
          }
        },
        taskProgressCallback: progressCallback,
      );
      final testTask = DownloadTask(
        url: url,
        filename: largeFilename,
        updates: Updates.statusAndProgress,
        allowPause: true,
      );
      final destinationFile = File(await testTask.filePath());
      if (destinationFile.existsSync()) {
        destinationFile.deleteSync();
      }
      expect(await FileDownloader().enqueue(testTask), isTrue);
      await significantProgressCompleter.future;
      expect(await FileDownloader().pause(testTask), isTrue);
      await pausedCompleter.future;
      expect(lastStatus, equals(TaskStatus.paused));

      final downloader = FileDownloader().downloaderForTesting;
      final resumeData = await downloader.getResumeData(testTask.taskId);
      expect(resumeData, isNotNull);
      if (overrideETag != null) {
        await downloader.setResumeData(
          ResumeData(
            testTask,
            resumeData!.data,
            resumeData.requiredStartByte,
            overrideETag,
          ),
        );
      }
      statusCallbackCompleter = Completer<void>();
      expect(await FileDownloader().resume(testTask), isTrue);
      await statusCallbackCompleter.future;
      return (testTask, destinationFile, resumeData);
    }

    test(
      'configure allowResumeOnWeakEtag returns expected status per platform',
      timeout: const Timeout(Duration(minutes: 2)),
      () async {
        final expectedStatus = Platform.isIOS ? 'not implemented' : '';
        for (final arg in [true, Config.always, false, Config.never]) {
          final result = await FileDownloader().configure(
            globalConfig: (Config.allowResumeOnWeakEtag, arg),
          );
          expect(
            result,
            equals([(Config.allowResumeOnWeakEtag, expectedStatus)]),
          );
        }

        if (Platform.isAndroid) {
          final androidResult = await FileDownloader().configure(
            androidConfig: (Config.allowResumeOnWeakEtag, true),
          );
          expect(androidResult, equals([(Config.allowResumeOnWeakEtag, '')]));
        } else if (Platform.isMacOS || Platform.isLinux || Platform.isWindows) {
          final desktopResult = await FileDownloader().configure(
            desktopConfig: (Config.allowResumeOnWeakEtag, true),
          );
          expect(desktopResult, equals([(Config.allowResumeOnWeakEtag, '')]));
        } else if (Platform.isIOS) {
          final iOSResult = await FileDownloader().configure(
            iOSConfig: (Config.allowResumeOnWeakEtag, true),
          );
          expect(
            iOSResult,
            equals([(Config.allowResumeOnWeakEtag, 'not implemented')]),
          );
        }
      },
    );

    testWidgets(
      'off: resumes when a strong ETag is unchanged',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        await configureAllowResumeOnWeakEtag(false);
        final (_, destinationFile, resumeData) = await pauseAndResume(
          url: '$urlWithContentLength?duration=3',
        );
        try {
          expect(resumeData?.eTag?.startsWith('W/'), isFalse);
          expect(lastStatus, equals(TaskStatus.complete));
          expect(lastException, isNull);
          expect(await fileEqualsLargeTestFile(destinationFile), isTrue);
        } finally {
          if (destinationFile.existsSync()) {
            destinationFile.deleteSync();
          }
        }
      },
      skip: Platform.isIOS,
    );

    testWidgets(
      'off: does not resume when a weak ETag is unchanged',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        await configureAllowResumeOnWeakEtag(false);
        final (_, destinationFile, resumeData) = await pauseAndResume(
          url: '$urlWithContentLength?weak_etag=true&duration=3',
        );
        try {
          expect(resumeData?.eTag?.startsWith('W/'), isTrue);
          expect(lastStatus, equals(TaskStatus.failed));
          expect(
            lastException?.description,
            equals('Cannot resume: ETag is not identical, or is weak'),
          );
        } finally {
          if (destinationFile.existsSync()) {
            destinationFile.deleteSync();
          }
        }
      },
      skip: Platform.isIOS,
    );

    testWidgets(
      'on: resumes when a weak ETag is unchanged',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        await configureAllowResumeOnWeakEtag(true);
        final (_, destinationFile, resumeData) = await pauseAndResume(
          url: '$urlWithContentLength?weak_etag=true&duration=3',
        );
        try {
          expect(resumeData?.eTag?.startsWith('W/'), isTrue);
          expect(lastStatus, equals(TaskStatus.complete));
          expect(lastException, isNull);
          expect(await fileEqualsLargeTestFile(destinationFile), isTrue);
        } finally {
          if (destinationFile.existsSync()) {
            destinationFile.deleteSync();
          }
        }
      },
      skip: Platform.isIOS,
    );

    testWidgets(
      'on: does not resume when a weak ETag has changed',
      timeout: const Timeout(Duration(minutes: 2)),
      (widgetTester) async {
        await configureAllowResumeOnWeakEtag(true);
        final (_, destinationFile, resumeData) = await pauseAndResume(
          url: '$urlWithContentLength?weak_etag=true&duration=3',
          overrideETag: 'W/"different-weak-etag"',
        );
        try {
          expect(resumeData?.eTag?.startsWith('W/'), isTrue);
          expect(lastStatus, equals(TaskStatus.failed));
          expect(
            lastException?.description,
            equals('Cannot resume: ETag is not identical, or is weak'),
          );
        } finally {
          if (destinationFile.existsSync()) {
            destinationFile.deleteSync();
          }
        }
      },
      skip: Platform.isIOS,
    );
  });
}
