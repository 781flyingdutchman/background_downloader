import 'dart:io';

import 'package:path/path.dart' as p;

import '../models.dart';
import '../task.dart';

/// Execution context passed to every [LogicalTaskHandler] callback.
///
/// Provides access to the parent [task], mutable per-task JSON [state],
/// active sub-task IDs, an auto-cleaned scratch [workingDirectory], and
/// plugin-free path resolution using fresh [BaseDirectory] paths supplied by
/// the platform on each invocation.
final class LogicalTaskContext {
  /// The parent [LogicalTask].
  final LogicalTask task;

  /// Mutable per-task JSON-serializable state map.
  ///
  /// Loaded by the platform before invoking the handler and atomically
  /// persisted when the handler returns (unless the task reaches a final state,
  /// at which point the task's record and working directory are cleaned up).
  final Map<String, dynamic> state;

  /// Currently active child sub-task IDs tracked by the platform.
  final List<String> activeSubTaskIds;

  /// Relative path under [BaseDirectory.applicationSupport] for this task's
  /// dedicated scratch directory.
  ///
  /// Use `baseDirectory: BaseDirectory.applicationSupport` and
  /// `directory: context.workingDirectoryRelativePath` when creating temporary
  /// sub-tasks so paths remain valid even if iOS relocates the app container.
  final String workingDirectoryRelativePath;

  final Map<BaseDirectory, String> _baseDirectories;

  LogicalTaskContext({
    required this.task,
    required Map<String, dynamic> state,
    required List<String> activeSubTaskIds,
    required this.workingDirectoryRelativePath,
    required Map<BaseDirectory, String> baseDirectories,
  }) : state = Map<String, dynamic>.from(state),
       activeSubTaskIds = List<String>.unmodifiable(activeSubTaskIds),
       _baseDirectories = Map<BaseDirectory, String>.unmodifiable(
         baseDirectories,
       );

  /// Dedicated per-task scratch directory under [BaseDirectory.applicationSupport].
  ///
  /// Resolved fresh on every invocation and automatically removed when the
  /// parent [LogicalTask] reaches a final state.
  Directory get workingDirectory => Directory(
    p.join(
      baseDirectoryPath(BaseDirectory.applicationSupport),
      workingDirectoryRelativePath,
    ),
  );

  /// Resolves the current platform directory path for [baseDirectory] using the
  /// fresh paths injected for this invocation (safe without `path_provider`).
  String baseDirectoryPath(BaseDirectory baseDirectory) {
    final path = _baseDirectories[baseDirectory];
    if (path == null) {
      throw StateError(
        'BaseDirectory path for $baseDirectory was not provided to LogicalTaskContext',
      );
    }
    return path;
  }

  /// Resolves the local file path of [task] (either the parent [LogicalTask]
  /// or any sub-task) using the fresh [baseDirectories] map.
  String filePath(Task task, {String? withFilename}) {
    if (task is MultiUploadTask && withFilename == null) {
      return '';
    }
    if (task case final UriTask uriTask) {
      if (uriTask.fileUri case final uri? when uri.scheme == 'file') {
        return uri.toFilePath(windows: Platform.isWindows);
      }
      if (uriTask.directoryUri case final dirUri?
          when dirUri.scheme == 'file') {
        return p.join(
          dirUri.toFilePath(windows: Platform.isWindows),
          withFilename ?? task.filename,
        );
      }
    }
    final basePath = baseDirectoryPath(task.baseDirectory);
    return p.join(basePath, task.directory, withFilename ?? task.filename);
  }
}
