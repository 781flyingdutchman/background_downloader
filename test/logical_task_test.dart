import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

@pragma('vm:entry-point')
LogicalTaskHandler _twoPhaseHandlerFactory() => _TwoPhaseTestHandler();

@pragma('vm:entry-point')
LogicalTaskHandler _throwingHandlerFactory() => _ThrowingTestHandler();

@pragma('vm:entry-point')
LogicalTaskHandler _selectiveResumeHandlerFactory() =>
    _SelectiveResumeTestHandler();

final class _TwoPhaseTestHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    context.state['phase'] = 1;
    context.state['statusUpdatesSeen'] = 0;
    final sub1 = DownloadTask(
      taskId: '${context.task.taskId}_sub1',
      url: 'http://example.invalid/step1',
      filename: 'step1.txt',
      directory: context.workingDirectoryRelativePath,
      baseDirectory: BaseDirectory.applicationSupport,
      retries: context.task.retries,
    );
    return LogicalTaskResponse(
      tasksToEnqueue: [LogicalSubTaskRequest(sub1, progressWeight: 0.4)],
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async {
    context.state['statusUpdatesSeen'] =
        ((context.state['statusUpdatesSeen'] as num?)?.toInt() ?? 0) + 1;
    if (update.status != TaskStatus.complete) {
      return LogicalTaskResponse.fail(
        context.task,
        update.exception ?? TaskException('Sub-task failed: ${update.status}'),
      );
    }
    final phase = (context.state['phase'] as num).toInt();
    if (phase == 1) {
      context.state['phase'] = 2;
      final sub2 = DownloadTask(
        taskId: '${context.task.taskId}_sub2',
        url: 'http://example.invalid/step2',
        filename: 'step2.txt',
        directory: context.workingDirectoryRelativePath,
        baseDirectory: BaseDirectory.applicationSupport,
        retries: context.task.retries,
      );
      return LogicalTaskResponse(
        tasksToEnqueue: [LogicalSubTaskRequest(sub2, progressWeight: 0.5)],
      );
    }
    final s1 = await File(p.join(context.workingDirectory.path, 'step1.txt'))
        .readAsString();
    final s2 = await File(p.join(context.workingDirectory.path, 'step2.txt'))
        .readAsString();
    final dest = File(context.filePath(context.task));
    await dest.parent.create(recursive: true);
    await dest.writeAsString(
      '$s1|$s2|seen=${context.state['statusUpdatesSeen']}',
    );
    return const LogicalTaskResponse(
      status: TaskStatus.complete,
      progress: 1.0,
    );
  }
}

final class _ThrowingTestHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async =>
      LogicalTaskResponse(
        tasksToEnqueue: [
          LogicalSubTaskRequest(
            DownloadTask(
              taskId: '${context.task.taskId}_sub',
              url: 'http://example.invalid/slow',
              filename: 'slow.bin',
              directory: context.workingDirectoryRelativePath,
              baseDirectory: BaseDirectory.applicationSupport,
            ),
            progressWeight: 0.5,
          ),
        ],
        status: TaskStatus.running,
      );

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async {
    throw StateError('Boom inside handler');
  }
}

final class _SelectiveResumeTestHandler extends LogicalTaskHandler {
  @override
  Future<LogicalTaskResponse> onStart(LogicalTaskContext context) async {
    final sub1 = DownloadTask(
      taskId: '${context.task.taskId}_sub1',
      url: 'http://example.invalid/s1',
      filename: 's1.bin',
      directory: context.workingDirectoryRelativePath,
      baseDirectory: BaseDirectory.applicationSupport,
    );
    final sub2 = DownloadTask(
      taskId: '${context.task.taskId}_sub2',
      url: 'http://example.invalid/s2',
      filename: 's2.bin',
      directory: context.workingDirectoryRelativePath,
      baseDirectory: BaseDirectory.applicationSupport,
    );
    return LogicalTaskResponse(
      tasksToEnqueue: [
        LogicalSubTaskRequest(sub1, progressWeight: 0.5),
        LogicalSubTaskRequest(sub2, progressWeight: 0.5),
      ],
      status: TaskStatus.running,
    );
  }

  @override
  Future<LogicalTaskResponse> onResume(LogicalTaskContext context) async =>
      LogicalTaskResponse(
        taskIdsToResume: [
          '${context.task.taskId}_sub1',
          '${context.task.taskId}_sub1',
          'nonexistent',
        ],
        status: TaskStatus.running,
      );

  @override
  Future<LogicalTaskResponse> onSubTaskStatusUpdate(
    LogicalTaskContext context,
    TaskStatusUpdate update,
  ) async => switch (update.status) {
    .complete when update.task.taskId.endsWith('_sub1') => LogicalTaskResponse(
      taskIdsToResume: ['${context.task.taskId}_sub2'],
    ),
    .complete => const LogicalTaskResponse(
      status: TaskStatus.complete,
      progress: 1.0,
    ),
    _ => LogicalTaskResponse.fail(
      context.task,
      update.exception ?? TaskException('Sub-task failed: ${update.status}'),
    ),
  };
}

void main() {
  group('LogicalTask models and serialization', () {
    test('SubTaskOptions and TaskOptions JSON round-trip', () {
      final bare = TaskOptions();
      final bareJson = bare.toJson();
      expect(bareJson.containsKey('subTaskOptions'), isFalse);

      const subOpts = SubTaskOptions('parent-123', 0.25);
      final withSub = bare.copyWith(subTaskOptions: subOpts);
      final encoded = withSub.toJson();
      expect(encoded['subTaskOptions'], {
        'parentTaskId': 'parent-123',
        'progressWeight': 0.25,
      });

      final decoded = TaskOptions.fromJson(encoded);
      expect(decoded.subTaskOptions, equals(subOpts));
      expect(decoded.subTaskOptions?.parentTaskId, 'parent-123');
      expect(decoded.subTaskOptions?.progressWeight, 0.25);
    });

    test('LogicalTask JSON round-trip via Task.createFromJson', () {
      final task = LogicalTask(
        protocol: 'custom_proto',
        protocolData: {'quality': 'high', 'maxParallel': 3},
        taskId: 'logical-1',
        filename: 'output.bin',
        directory: 'downloads',
        baseDirectory: BaseDirectory.applicationDocuments,
        allowPause: true,
        retries: 2,
        updates: Updates.statusAndProgress,
      );
      expect(task.url, isEmpty);

      final roundTrip = Task.createFromJson(task.toJson());
      expect(roundTrip, isA<LogicalTask>());
      final logical = roundTrip as LogicalTask;
      expect(logical.taskId, 'logical-1');
      expect(logical.protocol, 'custom_proto');
      expect(logical.protocolData, {'quality': 'high', 'maxParallel': 3});
      expect(logical.allowPause, isTrue);
      expect(logical.retries, 2);
      expect(logical.filename, 'output.bin');
    });

    test('LogicalTaskEvent accepts Map or JSON String for logicalTask', () {
      final task = LogicalTask(
        protocol: 'p',
        protocolData: {'k': 'v'},
        taskId: 'lt-ev',
        filename: 'out.txt',
      );
      final eventJson = {
        'protocol': 'p',
        'eventType': LogicalTaskEventType.start.index,
        'logicalTask': jsonEncode(task.toJson()),
        'state': {'step': 1},
        'activeSubTaskIds': ['sub-a'],
        'workingDirectoryRelativePath':
            'background_downloader/logical_tasks/lt-ev/work',
        'baseDirectories': {'2': '/tmp/support'},
      };
      final decodedFromString = LogicalTaskEvent.fromJson(eventJson);
      expect(decodedFromString.logicalTask.taskId, 'lt-ev');
      expect(decodedFromString.logicalTask.protocolData, {'k': 'v'});

      final decodedFromMap = LogicalTaskEvent.fromJson(
        decodedFromString.toJson(),
      );
      expect(decodedFromMap.logicalTask.taskId, 'lt-ev');
      expect(decodedFromMap.state, {'step': 1});
    });

    test('LogicalTaskResponse JSON round-trip with timeRemainingMillis', () {
      final subTask = DownloadTask(url: 'https://example.com/a.bin');
      final response = LogicalTaskResponse(
        tasksToEnqueue: [
          LogicalSubTaskRequest(
            subTask,
            progressWeight: 0.5,
            delay: const Duration(milliseconds: 250),
          ),
        ],
        taskIdsToPause: const ['p1'],
        taskIdsToResume: const ['r1', 'r2'],
        taskIdsToCancel: const ['c1'],
        status: TaskStatus.running,
        progress: 0.35,
        expectedFileSize: 1024,
        networkSpeed: 1.5,
        timeRemaining: const Duration(seconds: 12),
        canResume: true,
        updatedState: {'done': false},
      );
      final decoded = LogicalTaskResponse.fromJson(response.toJson());
      expect(decoded.tasksToEnqueue, hasLength(1));
      expect(decoded.tasksToEnqueue!.first.progressWeight, 0.5);
      expect(
        decoded.tasksToEnqueue!.first.delay,
        const Duration(milliseconds: 250),
      );
      expect(decoded.taskIdsToPause, ['p1']);
      expect(decoded.taskIdsToResume, ['r1', 'r2']);
      expect(decoded.taskIdsToCancel, ['c1']);
      expect(decoded.status, TaskStatus.running);
      expect(decoded.progress, 0.35);
      expect(decoded.expectedFileSize, 1024);
      expect(decoded.timeRemaining, const Duration(seconds: 12));
      expect(decoded.canResume, isTrue);
      expect(decoded.updatedState, {'done': false});

      final updated = response.withUpdatedState({'done': true});
      expect(updated.taskIdsToResume, ['r1', 'r2']);
      expect(updated.updatedState, {'done': true});
    });

    test('LogicalTaskContext resolves workingDirectory and filePath', () {
      final task = LogicalTask(
        protocol: 'p',
        taskId: 'ctx-1',
        filename: 'final.dat',
        directory: 'sub',
        baseDirectory: BaseDirectory.applicationDocuments,
      );
      final ctx = LogicalTaskContext(
        task: task,
        state: {},
        activeSubTaskIds: const [],
        workingDirectoryRelativePath:
            'background_downloader/logical_tasks/ctx-1/work',
        baseDirectories: {
          BaseDirectory.applicationDocuments: '/sandbox/docs',
          BaseDirectory.applicationSupport: '/sandbox/support',
        },
      );
      expect(
        ctx.workingDirectory.path,
        p.join(
          '/sandbox/support',
          'background_downloader/logical_tasks/ctx-1/work',
        ),
      );
      expect(
        ctx.baseDirectoryPath(BaseDirectory.applicationDocuments),
        '/sandbox/docs',
      );
      expect(ctx.filePath(task), p.join('/sandbox/docs', 'sub', 'final.dat'));
    });
  });

  group('LogicalTaskCoordinator', () {
    late Directory tempRoot;
    late Directory docsDir;
    late Directory supportDir;
    late List<TaskStatusUpdate> statusUpdates;
    late List<TaskProgressUpdate> progressUpdates;
    late List<(String, bool)> canResumeEvents;
    late Map<String, Task> enqueuedSubTasks;
    late List<String> canceledSubTaskIds;
    late Map<String, ResumeData?> pausedResumeData;
    late LogicalTaskCoordinator coordinator;

    Future<Map<String, String>> baseDirs() async => {
      BaseDirectory.applicationDocuments.index.toString(): docsDir.path,
      BaseDirectory.applicationSupport.index.toString(): supportDir.path,
      BaseDirectory.temporary.index.toString(): tempRoot.path,
      BaseDirectory.applicationLibrary.index.toString(): supportDir.path,
      BaseDirectory.root.index.toString(): '/',
    };

    LogicalTaskCoordinator createCoordinator() => LogicalTaskCoordinator(
      enqueueSubTask: (subTask, {resumeData}) async {
        enqueuedSubTasks[subTask.taskId] = subTask;
        return true;
      },
      pauseSubTask: (subTask) async {
        final resume = pausedResumeData[subTask.taskId];
        if (resume == null) {
          return false;
        }
        Future<void>.microtask(() async {
          await coordinator.handleSubTaskResumeData(resume);
          await coordinator.handleSubTaskStatusUpdate(
            TaskStatusUpdate(subTask, TaskStatus.paused),
          );
        });
        return true;
      },
      cancelSubTasks: (ids) async {
        canceledSubTaskIds.addAll(ids);
        return true;
      },
      emitStatusUpdate: statusUpdates.add,
      emitProgressUpdate: progressUpdates.add,
      emitCanResume: (t, canResume) =>
          canResumeEvents.add((t.taskId, canResume)),
      baseDirectoriesProvider: baseDirs,
      retryDelayCalculator: (_, _) => const Duration(milliseconds: 20),
    );

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('lt_coord_test_');
      docsDir = Directory(p.join(tempRoot.path, 'docs'))..createSync();
      supportDir = Directory(p.join(tempRoot.path, 'support'))..createSync();
      statusUpdates = [];
      progressUpdates = [];
      canResumeEvents = [];
      enqueuedSubTasks = {};
      canceledSubTaskIds = [];
      pausedResumeData = {};
      coordinator = createCoordinator();
    });

    tearDown(() async {
      coordinator.clear();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('rejects unregistered protocol', () async {
      final task = LogicalTask(protocol: 'missing', taskId: 'missing-1');
      expect(await coordinator.enqueue(task), isFalse);
      expect(statusUpdates, isEmpty);
    });

    test('multi-step orchestration, weighted progress, and cleanup', () async {
      coordinator.registerHandler('two_phase', _twoPhaseHandlerFactory);
      final task = LogicalTask(
        protocol: 'two_phase',
        taskId: 'lt-two-phase',
        filename: 'merged.txt',
        allowPause: true,
        updates: Updates.statusAndProgress,
      );

      expect(await coordinator.enqueue(task), isTrue);
      expect(canResumeEvents, contains(('lt-two-phase', true)));
      // Sub-tasks are NOT visible in coordinator.allTasks
      expect(coordinator.allTasks().map((t) => t.taskId), ['lt-two-phase']);
      expect(enqueuedSubTasks.containsKey('lt-two-phase_sub1'), isTrue);

      final sub1 = enqueuedSubTasks['lt-two-phase_sub1']!;
      expect(sub1.options?.subTaskOptions?.parentTaskId, 'lt-two-phase');
      expect(sub1.options?.subTaskOptions?.progressWeight, 0.4);

      // Weighted progress: 0.4 * 0.5 = 0.20 (does not wake handler)
      expect(
        coordinator.handleSubTaskProgressUpdate(TaskProgressUpdate(sub1, 0.5)),
        isTrue,
      );
      expect(
        progressUpdates.any((u) => (u.progress - 0.2).abs() < 1e-6),
        isTrue,
      );

      // Complete sub1 -> handler enqueues sub2
      final workDir = Directory(p.join(supportDir.path, sub1.directory));
      await File(p.join(workDir.path, 'step1.txt')).writeAsString('PART1');
      await coordinator.handleSubTaskStatusUpdate(
        TaskStatusUpdate(sub1, TaskStatus.complete),
      );
      expect(enqueuedSubTasks.containsKey('lt-two-phase_sub2'), isTrue);

      final sub2 = enqueuedSubTasks['lt-two-phase_sub2']!;
      // Base progress is now 0.4; sub2 50% of 0.5 => 0.4 + 0.25 = 0.65
      coordinator.handleSubTaskProgressUpdate(TaskProgressUpdate(sub2, 0.5));
      expect(
        progressUpdates.any((u) => (u.progress - 0.65).abs() < 1e-6),
        isTrue,
      );

      // Complete sub2 -> parent completes
      await File(p.join(workDir.path, 'step2.txt')).writeAsString('PART2');
      await coordinator.handleSubTaskStatusUpdate(
        TaskStatusUpdate(sub2, TaskStatus.complete),
      );

      expect(statusUpdates.map((s) => s.status).toList(), [
        TaskStatus.enqueued,
        TaskStatus.running,
        TaskStatus.complete,
      ]);
      expect(progressUpdates.last.progress, 1.0);
      final mergedFile = File(p.join(docsDir.path, 'merged.txt'));
      expect(await mergedFile.readAsString(), 'PART1|PART2|seen=2');
      // Scratch dir & record cleaned up on terminal state
      expect(await workDir.parent.exists(), isFalse);
      expect(coordinator.allTasks(), isEmpty);
    });

    test(
      'native sub-task auto-retry only wakes handler after exhaustion',
      () async {
        coordinator.registerHandler('two_phase', _twoPhaseHandlerFactory);
        final task = LogicalTask(
          protocol: 'two_phase',
          taskId: 'lt-retry',
          filename: 'merged.txt',
          retries: 1,
        );
        await coordinator.enqueue(task);

        final sub1First = enqueuedSubTasks['lt-retry_sub1']!;
        expect(sub1First.retriesRemaining, 1);

        // First failure should auto-retry natively without failing parent
        await coordinator.handleSubTaskStatusUpdate(
          TaskStatusUpdate(
            sub1First,
            TaskStatus.failed,
            TaskHttpException('transient', 500),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));

        final sub1Retried = enqueuedSubTasks['lt-retry_sub1']!;
        expect(sub1Retried.retriesRemaining, 0);
        expect(
          statusUpdates.any((u) => u.status == TaskStatus.failed),
          isFalse,
        );

        // Second failure exhausts retries -> wakes handler -> fails parent
        await coordinator.handleSubTaskStatusUpdate(
          TaskStatusUpdate(
            sub1Retried,
            TaskStatus.failed,
            TaskHttpException('permanent', 500),
          ),
        );
        expect(statusUpdates.last.status, TaskStatus.failed);
        expect(statusUpdates.last.exception?.description, 'permanent');
      },
    );

    test(
      'pause, cold reload from record.json, and resume complete cleanly',
      () async {
        coordinator.registerHandler('two_phase', _twoPhaseHandlerFactory);
        final task = LogicalTask(
          protocol: 'two_phase',
          taskId: 'lt-pause',
          filename: 'resumed.txt',
          allowPause: true,
        );
        await coordinator.enqueue(task);
        final sub1 = enqueuedSubTasks['lt-pause_sub1']!;
        pausedResumeData[sub1.taskId] = ResumeData(sub1, 'resume-token-1');

        expect(await coordinator.pause('lt-pause'), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(statusUpdates.last.status, TaskStatus.paused);

        // Simulate restart with fresh coordinator reading persisted record.json
        final restartedStatusUpdates = <TaskStatusUpdate>[];
        final restartedCoordinator = LogicalTaskCoordinator(
          enqueueSubTask: (sub, {resumeData}) async {
            enqueuedSubTasks['resumed:${sub.taskId}'] = sub;
            expect(resumeData?.data, 'resume-token-1');
            return true;
          },
          pauseSubTask: (_) async => false,
          cancelSubTasks: (_) async => true,
          emitStatusUpdate: restartedStatusUpdates.add,
          emitProgressUpdate: progressUpdates.add,
          emitCanResume: (_, _) {},
          baseDirectoriesProvider: baseDirs,
        );
        restartedCoordinator.registerHandler(
          'two_phase',
          _twoPhaseHandlerFactory,
        );

        expect(await restartedCoordinator.resume(task), isTrue);
        expect(restartedStatusUpdates.last.status, TaskStatus.running);
        expect(enqueuedSubTasks.containsKey('resumed:lt-pause_sub1'), isTrue);
        restartedCoordinator.clear();
      },
    );

    test('cancel and reset cancel sub-tasks and remove scratch dir', () async {
      coordinator.registerHandler('two_phase', _twoPhaseHandlerFactory);
      final task = LogicalTask(
        protocol: 'two_phase',
        taskId: 'lt-cancel',
        group: 'g1',
        filename: 'x.txt',
      );
      await coordinator.enqueue(task);
      expect(await coordinator.reset('g1'), 1);
      expect(canceledSubTaskIds, contains('lt-cancel_sub1'));
      expect(statusUpdates.last.status, TaskStatus.canceled);
      expect(coordinator.allTasks(), isEmpty);
    });

    test(
      'handler uncaught exception fails parent and cancels sub-tasks',
      () async {
        coordinator.registerHandler('throwing', _throwingHandlerFactory);
        final task = LogicalTask(protocol: 'throwing', taskId: 'lt-throw');
        await coordinator.enqueue(task);
        final sub = enqueuedSubTasks['lt-throw_sub']!;
        await coordinator.handleSubTaskStatusUpdate(
          TaskStatusUpdate(sub, TaskStatus.complete),
        );
        expect(statusUpdates.last.status, TaskStatus.failed);
        expect(
          statusUpdates.last.exception?.description,
          contains('Boom inside handler'),
        );
        expect(coordinator.allTasks(), isEmpty);
      },
    );

    test('selective taskIdsToResume resumes only requested paused sub-tasks with saved ResumeData', () async {
      final enqueueEvents = <(String taskId, String? resumeToken)>[];
      final localStatusUpdates = <TaskStatusUpdate>[];
      late LogicalTaskCoordinator localCoordinator;
      localCoordinator = LogicalTaskCoordinator(
        enqueueSubTask: (subTask, {resumeData}) async {
          enqueueEvents.add((subTask.taskId, resumeData?.data));
          enqueuedSubTasks[subTask.taskId] = subTask;
          return true;
        },
        pauseSubTask: (subTask) async {
          Future<void>.microtask(() async {
            await localCoordinator.handleSubTaskResumeData(
              ResumeData(subTask, 'tok:${subTask.taskId}'),
            );
            await localCoordinator.handleSubTaskStatusUpdate(
              TaskStatusUpdate(subTask, TaskStatus.paused),
            );
          });
          return true;
        },
        cancelSubTasks: (_) async => true,
        emitStatusUpdate: localStatusUpdates.add,
        emitProgressUpdate: progressUpdates.add,
        emitCanResume: (_, _) {},
        baseDirectoriesProvider: baseDirs,
      );
      try {
        localCoordinator.registerHandler(
          'selective_resume',
          _selectiveResumeHandlerFactory,
        );
        final task = LogicalTask(
          protocol: 'selective_resume',
          taskId: 'lt-sel',
          filename: 'out.bin',
          allowPause: true,
        );
        await localCoordinator.enqueue(task);
        expect(enqueueEvents.map((e) => e.$1).toList(), [
          'lt-sel_sub1',
          'lt-sel_sub2',
        ]);
        enqueueEvents.clear();

        expect(await localCoordinator.pause('lt-sel'), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(localStatusUpdates.last.status, TaskStatus.paused);

        // Resume parent: handler requests only sub1 (with duplicate + nonexistent ID)
        expect(await localCoordinator.resume(task), isTrue);
        expect(localStatusUpdates.last.status, TaskStatus.running);
        expect(enqueueEvents, [('lt-sel_sub1', 'tok:lt-sel_sub1')]);
        enqueueEvents.clear();

        // Complete sub1: handler requests resuming sub2
        await localCoordinator.handleSubTaskStatusUpdate(
          TaskStatusUpdate(
            enqueuedSubTasks['lt-sel_sub1']!,
            TaskStatus.complete,
          ),
        );
        expect(enqueueEvents, [('lt-sel_sub2', 'tok:lt-sel_sub2')]);

        // Complete sub2: parent completes cleanly
        await localCoordinator.handleSubTaskStatusUpdate(
          TaskStatusUpdate(
            enqueuedSubTasks['lt-sel_sub2']!,
            TaskStatus.complete,
          ),
        );
        expect(localStatusUpdates.last.status, TaskStatus.complete);
        expect(localCoordinator.allTasks(), isEmpty);
      } finally {
        localCoordinator.clear();
      }
    });
  });
}
