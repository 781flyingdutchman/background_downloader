import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';

import 'dart:async';

import 'base_downloader.dart';
import 'exceptions.dart';
import 'models.dart';
import 'persistent_storage.dart';
import 'task.dart';

final Expando<Future<void> Function()> _databasePendingFlush =
    Expando<Future<void> Function()>();
final _inDatabaseUpdateZoneKey = Object();

/// Associates a pending-updates flush barrier with [database] for package
/// callers so reads/deletes observe completed background tracking writes.
void setDatabasePendingUpdatesFlush(
  Database database,
  Future<void> Function()? flush,
) {
  _databasePendingFlush[database] = flush;
}

/// Runs [action] inside a zone that bypasses [_waitForPendingUpdates], preventing
/// self-deadlock when the background updater itself queries [Database].
Future<T> runInDatabaseUpdateZone<T>(Future<T> Function() action) =>
    runZoned(action, zoneValues: {_inDatabaseUpdateZoneKey: true});

/// Persistent database used for tracking task status and progress.
///
/// Stores [TaskRecord] objects.
///
/// This object is accessed by the [FileDownloader] and [BaseDownloader]
interface class Database._internal(PersistentStorage persistentStorage) {
  static Database? _instance;
  late final PersistentStorage _storage;
  final StreamController<TaskRecord> _controller =
      StreamController<TaskRecord>.broadcast();
  final _log = Logger('Database');

  /// Return the [Database] singleton instance, and creates it if required
  factory Database(PersistentStorage persistentStorage) {
    _instance ??= Database._internal(persistentStorage);
    return _instance!;
  }

  this {
    assert(_instance == null);
    _storage = persistentStorage;
  }

  /// Direct access to the [PersistentStorage] object underlying the
  /// database. For testing only
  @visibleForTesting
  PersistentStorage get storage => _storage;

  /// Stream of [TaskRecord] updates, emitted after a record is updated in
  /// [PersistentStorage]
  Stream<TaskRecord> get updates => _controller.stream;

  /// Wait for any queued [BaseDownloader] tracking writes before external
  /// database reads or mutations.
  Future<void> _waitForPendingUpdates() async {
    if (Zone.current[_inDatabaseUpdateZoneKey] == true) {
      return;
    }
    await _databasePendingFlush[this]?.call();
  }

  /// Returns all [TaskRecord]
  ///
  /// Optionally, specify a [group] to filter by
  Future<List<TaskRecord>> allRecords({String? group}) async {
    await _waitForPendingUpdates();
    if (_storage case final NativePersistentStorage native) {
      return native.retrieveTaskRecords(group: group);
    }
    final allRecords = await _storage.retrieveAllTaskRecords();
    return group == null
        ? allRecords.toList()
        : allRecords.where((element) => element.group == group).toList();
  }

  /// Returns all [TaskRecord] older than [age]
  ///
  /// Optionally, specify a [group] to filter by
  Future<List<TaskRecord>> allRecordsOlderThan(
    Duration age, {
    String? group,
  }) async {
    final allRecordsInGroup = await allRecords(group: group);
    final now = DateTime.now();
    return allRecordsInGroup
        .where((record) => now.difference(record.task.creationTime) > age)
        .toList();
  }

  /// Returns all [TaskRecord] with [TaskStatus] [status]
  ///
  /// Optionally, specify a [group] to filter by
  Future<List<TaskRecord>> allRecordsWithStatus(
    TaskStatus status, {
    String? group,
  }) async {
    await _waitForPendingUpdates();
    if (_storage case final NativePersistentStorage native) {
      return native.retrieveTaskRecords(group: group, status: status);
    }
    final allRecordsInGroup = await allRecords(group: group);
    return allRecordsInGroup
        .where((record) => record.status == status)
        .toList();
  }

  /// Return [TaskRecord] for this [taskId] or null if not found
  Future<TaskRecord?> recordForId(String taskId) async {
    await _waitForPendingUpdates();
    return _storage.retrieveTaskRecord(taskId);
  }

  /// Return list of [TaskRecord] corresponding to the [taskIds]
  ///
  /// Only records that can be found in the database will be included in the
  /// list. TaskIds that cannot be found will be ignored.
  Future<List<TaskRecord>> recordsForIds(Iterable<String> taskIds) async {
    final records = await Future.wait(taskIds.map((id) => recordForId(id)));
    return records.whereType<TaskRecord>().toList();
  }

  /// Delete all records
  ///
  /// Optionally, specify a [group] to filter by
  Future<void> deleteAllRecords({String? group}) async {
    await _waitForPendingUpdates();
    if (_storage case final NativePersistentStorage native) {
      await native.removeTaskRecords(group: group);
      _updateCount = 0;
      return;
    }
    if (group == null) {
      await _storage.removeTaskRecord(null);
      _updateCount = 0;
      return;
    }
    final allRecordsInGroup = await allRecords(group: group);
    await deleteRecordsWithIds(
      allRecordsInGroup.map((record) => record.taskId),
    );
    _updateCount = 0;
  }

  /// Delete record with this [taskId]
  Future<void> deleteRecordWithId(String taskId) =>
      deleteRecordsWithIds([taskId]);

  /// Delete records with these [taskIds]
  Future<void> deleteRecordsWithIds(Iterable<String> taskIds) async {
    if (taskIds.any((id) => id.isEmpty)) {
      throw ArgumentError('taskId cannot be empty');
    }
    await _waitForPendingUpdates();
    if (_storage case final NativePersistentStorage native) {
      await native.removeTaskRecords(taskIds: taskIds.toList(growable: false));
      return;
    }
    await Future.wait(
      taskIds.map((taskId) => _storage.removeTaskRecord(taskId)),
    );
  }

  int _updateCount = 0;
  bool _autoClean = false;
  int? _maxRecordCount;
  Duration? _maxAge;
  bool _isCleaning = false;
  bool _waitingToClean = false;

  /// Whether automatic database cleanup is enabled
  bool get autoClean => _autoClean;

  /// Clean up the database by removing old records and/or keeping the number
  /// of records below a maximum.
  ///
  /// The [maxRecordCount] determines the maximum number of records to keep.
  /// The [maxAge] determines the maximum age of records to keep.
  /// If [autoClean] is true, the database will be cleaned automatically
  /// every 100th update.
  ///
  /// If both [maxRecordCount] and [maxAge] are null, the defaults are 500
  /// records and 10 days.
  ///
  /// The function returns immediately, but the actual cleanup happens
  /// asynchronously and is rate-limited to deleting 5 records per second.
  void cleanUp({int? maxRecordCount, Duration? maxAge, bool autoClean = true}) {
    _autoClean = autoClean;
    if (maxRecordCount == null && maxAge == null) {
      _maxRecordCount = 500;
      _maxAge = const Duration(days: 10);
    } else {
      _maxRecordCount = maxRecordCount;
      _maxAge = maxAge;
    }
    _cleanDatabase();
  }

  Future<void> _cleanDatabase() async {
    if (_isCleaning) {
      _waitingToClean = true;
      return;
    }
    _isCleaning = true;
    do {
      _waitingToClean = false;
      try {
        final allRecords = await this.allRecords();
        allRecords.sort(
          (a, b) => b.task.creationTime.compareTo(a.task.creationTime),
        ); // Newest first

        final recordsToDelete = <TaskRecord>{};
        final now = DateTime.now();
        // Check age
        if (_maxAge != null) {
          final maxAge = _maxAge!;
          recordsToDelete.addAll(
            allRecords.where(
              (record) => now.difference(record.task.creationTime) > maxAge,
            ),
          );
        }
        // Check count
        if (_maxRecordCount != null) {
          final count = _maxRecordCount!;
          if (allRecords.length > count) {
            // Because we sorted newly created first, the ones after 'count' are the oldest
            final recordsBeyondCount = allRecords.skip(count);
            recordsToDelete.addAll(recordsBeyondCount);
          }
        }
        _log.finest(
          'Database cleanup: ${recordsToDelete.length} out of ${allRecords.length} records to delete',
        );
        if (recordsToDelete.isNotEmpty) {
          // Rate limit deletion to ~5 per second
          for (final record in recordsToDelete) {
            await deleteRecordWithId(record.taskId);
            await Future.delayed(const Duration(milliseconds: 200));
          }
          _log.finest(
            'Database cleanup: ${recordsToDelete.length} records deleted}',
          );
        }
      } catch (e) {
        _log.warning('Error during database cleanup: $e');
      }
    } while (_waitingToClean);
    _isCleaning = false;
  }

  /// Update or insert the record in the database
  ///
  /// This is used by the [FileDownloader] to track tasks, and should not
  /// normally be used by the user of this package
  Future<void> updateRecord(TaskRecord record) async {
    await _waitForPendingUpdates();
    if (_autoClean) {
      _updateCount++;
      if (_updateCount % 100 == 0) {
        _cleanDatabase();
      }
    }
    await _storage.storeTaskRecord(record);
    if (_controller.hasListener) {
      _controller.add(record);
    }
  }

  /// Destroy the [Database] singleton instance
  ///
  /// For testing purposes only
  void destroy() {
    _databasePendingFlush[this] = null;
    _instance = null;
  }
}

/// Record containing task, task status and task progress.
///
/// [TaskRecord] represents the state of the task as recorded in persistent
/// storage if [FileDownloader.trackTasks] has been called to activate this.
final class TaskRecord(
  final Task task,
  final TaskStatus status,
  final double progress,
  final int expectedFileSize, [
  final TaskException? exception,
]) {
  /// Returns the group collection this record is stored under, which is
  /// the [task]'s [Task.group]
  String get group => task.group;

  /// Returns the record id, which is the [task]'s [Task.taskId]
  String get taskId => task.taskId;

  /// Create [TaskRecord] from [json]
  TaskRecord.fromJson(Map<String, dynamic> json)
    : this(
        Task.createFromJson(json),
        TaskStatus.values[(json['status'] as num?)?.toInt() ??
            TaskStatus.failed.index],
        (json['progress'] as num?)?.toDouble() ?? progressFailed,
        (json['expectedFileSize'] as num?)?.toInt() ?? -1,
        json['exception'] == null
            ? null
            : TaskException.fromJson(json['exception']),
      );

  /// Returns JSON map representation of this [TaskRecord]
  ///
  /// Note the [status], [progress] and [exception] fields are merged into
  /// the JSON map representation of the [task]
  Map<String, dynamic> toJson() {
    final json = task.toJson();
    json['status'] = status.index;
    json['progress'] = progress;
    json['expectedFileSize'] = expectedFileSize;
    json['exception'] = exception?.toJson();
    return json;
  }

  /// Copy with optional replacements. [exception] is always copied
  TaskRecord copyWith({
    Task? task,
    TaskStatus? status,
    double? progress,
    int? expectedFileSize,
  }) => TaskRecord(
    task ?? this.task,
    status ?? this.status,
    progress ?? this.progress,
    expectedFileSize ?? this.expectedFileSize,
    exception,
  );

  @override
  String toString() =>
      'DatabaseRecord{task: $task, status: $status, progress: $progress,'
      ' expectedFileSize: $expectedFileSize, exception: $exception}';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TaskRecord &&
          runtimeType == other.runtimeType &&
          task == other.task &&
          status == other.status &&
          progress == other.progress &&
          expectedFileSize == other.expectedFileSize &&
          exception == other.exception;

  @override
  int get hashCode =>
      task.hashCode ^ status.hashCode ^ progress.hashCode ^ exception.hashCode;
}
